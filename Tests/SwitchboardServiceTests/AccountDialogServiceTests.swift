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
  static let promptScreen = promptBoxScreen()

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

      #expect(card?.accountDialog?.canPick == true)
    }
  }

  /// A narrow pane wraps the Copy item, so the card offers neither Copy nor Exit. A wider pane draws the item
  /// whole, and the next capture must give the card that menu.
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

      #expect(narrow.accountDialog?.canPick == false)
      #expect(wide.id == narrow.id)
      #expect(wide.accountDialog?.canPick == true)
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
      service.showLivePane("s1")
      let result = service.queue.sync { () -> (started: Bool, pending: [String], pasting: Bool) in
        service.noteAccountDialog("s1", launch: launch, screen: Self.dialogScreen())
        let started = service.startPaste("s1", Service.QueuedMessage(text: "next", sent: nil)) != nil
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

  /// A redraw can show the ❯ marker on two items. That capture shows the dialog, so the prompt-box captures
  /// before and after it are not two misses in a row.
  @Test func aDialogWithTwoMarkersBetweenTwoMissesKeepsTheCard() throws {
    try withService { service, _ in
      let launch = try Self.movedAndResumed(service)
      let twoMarkers = Self.dialogScreen().replacingOccurrences(
        of: "    Exit Claude Code", with: "  ❯ Exit Claude Code")
      let card = service.queue.sync { () -> Card? in
        service.noteAccountDialog("s1", launch: launch, screen: Self.dialogScreen())
        service.noteAccountDialog("s1", launch: launch, screen: Self.promptScreen)
        service.noteAccountDialog("s1", launch: launch, screen: twoMarkers)
        service.noteAccountDialog("s1", launch: launch, screen: Self.promptScreen)
        return Self.accountCard(service)
      }

      #expect(card != nil)
    }
  }

  /// One capture of the open card's dialog, then the given captures. It returns whether the card is still open.
  static func cardStaysOpen(_ service: Service, after screens: [String]) throws -> Bool {
    let launch = try movedAndResumed(service)
    return service.queue.sync {
      service.noteAccountDialog("s1", launch: launch, screen: dialogScreen())
      for screen in screens { service.noteAccountDialog("s1", launch: launch, screen: screen) }
      return accountCard(service) != nil
    }
  }

  /// Captures that show a part of the dialog and that the menu reader can't read.
  static let unreadDialogs: [String] = [
    dialogScreen().replacingOccurrences(of: "  enter to confirm · esc to exit", with: "  enter to confirm · esc to…"),
    dialogScreen().replacingOccurrences(
      of: "  enter to confirm · esc to exit", with: "  enter to confirm ·\n  esc to exit"),
    dialogScreen().replacingOccurrences(of: "  Logged in as  \(login)", with: "  Logged in as  other@example.com"),
    dialogScreen().components(separatedBy: "\n").suffix(6).joined(separator: "\n"),
  ]

  /// A resize can cut or wrap the dialog for as long as the pane stays small. The dialog has not left.
  @Test(arguments: unreadDialogs)
  func capturesThatShowAPartOfTheDialogNeverCloseTheCard(_ screen: String) throws {
    try withService { service, _ in
      let stays = try Self.cardStaysOpen(service, after: [screen, screen, screen])

      #expect(stays)
    }
  }

  /// A blank capture and another dialog's capture show neither the prompt box nor the dialog, so they are no check.
  @Test(arguments: ["", "\n\n", "──────────────\n  Do you trust this folder?\n  Enter to confirm · Esc to cancel"])
  func capturesThatShowNeitherThePromptBoxNorTheDialogNeverCloseTheCard(_ screen: String) throws {
    try withService { service, _ in
      let stays = try Self.cardStaysOpen(service, after: [screen, screen, Self.promptScreen, screen])

      #expect(stays)
    }
  }

  @Test func twoPromptBoxCapturesInARowCloseTheCard() throws {
    try withService { service, _ in
      let stays = try Self.cardStaysOpen(service, after: [Self.promptScreen, Self.promptScreen])

      #expect(!stays)
    }
  }

  /// A prompt box above a part of the dialog is no miss: Enter still picks the dialog's item.
  @Test func aPromptBoxAboveTheDialogNeverClosesTheCard() throws {
    try withService { service, _ in
      let screen = Self.promptScreen + "\n" + Self.unreadDialogs[0]

      let stays = try Self.cardStaysOpen(service, after: [screen, screen, screen])

      #expect(stays)
    }
  }

  /// A capture whose menu sbd can't read still opens the card, which then offers only the terminal.
  @Test func aCaptureWithAnUnreadMenuOpensACardThatPicksNothing() throws {
    try withService { service, _ in
      let launch = try Self.movedAndResumed(service)

      let card = service.queue.sync {
        service.noteAccountDialog("s1", launch: launch, screen: Self.dialogScreen(copy: Self.wrappedCopy))
        return Self.accountCard(service)
      }

      #expect(card?.accountDialog?.items == [])
      #expect(card?.accountDialog?.canPick == false)
    }
  }

  // MARK: The paste gate

  static func ready(_ service: Service) -> Bool { service.readyForPaste("s1", now: nowMs() + 60_000) }

  /// The second prompt-box capture settles the launch, lets a paste through, and schedules the queued messages,
  /// which no other event would deliver.
  @Test func twoPromptBoxCapturesLetAMovedLaunchPasteAndScheduleTheQueue() throws {
    try withService { service, _ in
      let launch = try Self.movedAndResumed(service)
      let result = service.queue.sync { () -> (ready: [Bool], generations: [Int?]) in
        service.entries["s1"]?.pending = [Service.QueuedMessage(text: "next", sent: nil)]
        var ready = [Self.ready(service)]
        var generations = [service.entries["s1"]?.deliveryGeneration]
        for _ in 0..<2 {
          service.noteAccountDialog("s1", launch: launch, screen: Self.promptScreen)
          ready.append(Self.ready(service))
          generations.append(service.entries["s1"]?.deliveryGeneration)
        }
        // The scheduled delivery would paste into a pane that the test never made.
        service.entries["s1"]?.pending = []
        return (ready, generations)
      }
      let before = try #require(result.generations[0])

      #expect(result.ready == [false, false, true])
      #expect(result.generations == [before, before, before + 1])
    }
  }

  /// A part of the dialog between two prompt-box captures starts the count again.
  @Test func aPartOfTheDialogBetweenPromptBoxCapturesKeepsHoldingThePaste() throws {
    try withService { service, _ in
      let launch = try Self.movedAndResumed(service)
      let ready = service.queue.sync { () -> Bool in
        for screen in [Self.promptScreen, Self.unreadDialogs[1], Self.promptScreen] {
          service.noteAccountDialog("s1", launch: launch, screen: screen)
        }
        return Self.ready(service)
      }

      #expect(!ready)
    }
  }

  @Test func aMovedLaunchWhoseCardLeftTakesAPaste() throws {
    try withService { service, _ in
      let launch = try Self.movedAndResumed(service)
      let ready = service.queue.sync { () -> [Bool] in
        service.noteAccountDialog("s1", launch: launch, screen: Self.dialogScreen())
        let open = Self.ready(service)
        service.noteAccountDialog("s1", launch: launch, screen: Self.promptScreen)
        service.noteAccountDialog("s1", launch: launch, screen: Self.promptScreen)
        return [open, Self.ready(service)]
      }

      #expect(ready == [false, true])
    }
  }

  /// The paste queue reads the prompt box before the state queue starts the paste, and a new launch can come
  /// between the two.
  @Test func aPasteThatStartsBeforeTheLaunchSettledGoesBackToTheQueue() throws {
    try withService { service, _ in
      _ = try Self.movedAndResumed(service)
      service.showLivePane("s1")
      let result = service.queue.sync { () -> (started: Bool, pending: [String]) in
        let started = service.startPaste("s1", Service.QueuedMessage(text: "next", sent: nil)) != nil
        let pending = service.entries["s1"]?.pending.map(\.text) ?? []
        service.entries["s1"]?.pending = []
        return (started, pending)
      }

      #expect(!result.started)
      #expect(result.pending == ["next"])
    }
  }

  /// A session that never moved keeps the paste rule that it had before the account dialog's card.
  @Test func aSessionThatNeverMovedTakesAPasteWithNoCapture() throws {
    try withService { service, _ in
      let s = Session(id: "s1", name: "t", cwd: "/tmp", branch: nil, claudeSessionId: "c-s1", model: nil, created: 0)
      try service.store.save(s)
      let ready = service.queue.sync { () -> Bool in
        service.entries["s1"] = Service.Entry(session: s)
        service.record("s1", "resumed", ["trigger": .string(LaunchTrigger.send.rawValue)])
        service.record("s1", "SessionStart", ["source": "resume"])
        return Self.ready(service)
      }

      #expect(ready)
    }
  }

  // MARK: A session on a host

  /// Adds the session s1 on a host and resumes it with "first". Its claude reported SessionStart. It returns the
  /// launch. It runs on the state queue.
  private func resumedOnHost(_ service: Service) throws -> Int64 {
    let s = remoteSession("s1")
    try service.store.save(s)
    service.entries["s1"] = Service.Entry(session: s)
    _ = try recordResume(service, with: "first")
    service.record("s1", "SessionStart", ["source": "resume"])
    return try #require(service.entries["s1"]?.facts.lastLaunch)
  }

  /// What the tick would start for s1 a minute after the launch, in this sbd and in one that replayed the log.
  private func relaunches(_ service: Service, _ home: Home, _ launch: Int64) throws -> [LaunchTrigger?] {
    let restarted = try Service(home: home, sbPath: "/usr/bin/true")
    defer { for link in restarted.sites.all.values.map(\.link) { link.disconnect() } }
    try onLargeStack { try restarted.load() }
    return try [service, restarted].map { sbd in
      try sbd.queue.sync { Service.relaunchTrigger(try #require(sbd.entries["s1"]), now: launch + 60_000) }
    }
  }

  @Test func anExitAtTheDialogOnAHostStartsNothingForTheMessagesThatWaited() throws {
    try withHostService { service, home in
      let launch = try service.queue.sync {
        let launch = try resumedOnHost(service)
        service.noteAccountDialog("s1", launch: launch, screen: Self.dialogScreen())
        try #require(Self.accountCard(service) != nil)
        _ = try service.queueMessage("s1", "next", by: .you)
        // sbd has no read of this host. A read after the message would show claude at the dialog.
        service.record("s1", SessionFacts.launchSeenEvent)
        service.noteExit("s1", now: nowMs())
        #expect(service.entries["s1"]?.pending.map(\.text) == ["first", "next"])
        return launch
      }

      #expect(try relaunches(service, home, launch) == [nil, nil])
    }
  }

  @Test func aMessageAfterTheExitOnAHostStartsClaude() throws {
    try withHostService { service, home in
      let launch = try service.queue.sync {
        let launch = try resumedOnHost(service)
        service.noteAccountDialog("s1", launch: launch, screen: Self.dialogScreen())
        service.noteExit("s1", now: nowMs())
        _ = try service.queueMessage("s1", "next", by: .you)
        return launch
      }

      #expect(try relaunches(service, home, launch) == [.pending, .pending])
    }
  }

  /// sbd presses Enter on Copy and doesn't wait for the dialog to leave, so the next check can still show it.
  @Test func aDialogThatStillShowsAfterTheAnswerOpensNoSecondCardOnAHost() throws {
    try withHostService { service, _ in
      try service.queue.sync {
        let launch = try resumedOnHost(service)
        service.noteAccountDialog("s1", launch: launch, screen: Self.dialogScreen())
        let card = try #require(Self.accountCard(service))
        service.record("s1", "answered", ["card": .number(Double(card.id)), "behavior": "allow"])

        service.noteAccountDialog("s1", launch: launch, screen: Self.dialogScreen())

        #expect(Self.accountCard(service) == nil)
      }
    }
  }

  // MARK: Text that resembles the dialog

  /// The prompt box with a conversation above it that quotes the whole dialog.
  static let quotedDialogScreen = dialogScreen() + "\n" + promptScreen

  @Test func aQuoteOfTheDialogAboveThePromptBoxNeitherKeepsTheCardNorHoldsThePaste() throws {
    try withService { service, _ in
      let stays = try Self.cardStaysOpen(service, after: [Self.quotedDialogScreen, Self.quotedDialogScreen])

      #expect(!stays)
    }
    try withService { service, _ in
      let launch = try Self.movedAndResumed(service)
      let ready = service.queue.sync { () -> Bool in
        for _ in 0..<2 { service.noteAccountDialog("s1", launch: launch, screen: Self.quotedDialogScreen) }
        return Self.ready(service)
      }

      #expect(ready)
    }
  }

  /// A status line under the prompt box that reads like the dialog's footer.
  static let statusLineScreen = promptScreen + "\n  esc to exit"

  @Test func aStatusLineLikeTheFooterStopsHoldingThePasteAfterTheLimit() throws {
    try withService { service, _ in
      let launch = try Self.movedAndResumed(service)
      let result = service.queue.sync { () -> (ready: [Bool], scheduled: Bool) in
        let before = service.entries["s1"]?.deliveryGeneration
        service.entries["s1"]?.pending = [Service.QueuedMessage(text: "next", sent: nil)]
        var ready: [Bool] = []
        for _ in 0..<StartupDialogWatch.lonePartChecks {
          service.noteAccountDialog("s1", launch: launch, screen: Self.statusLineScreen)
          ready.append(Self.ready(service))
        }
        let scheduled = service.entries["s1"]?.deliveryGeneration != before
        // The scheduled delivery would paste into a pane that the test never made.
        service.entries["s1"]?.pending = []
        return (ready, scheduled)
      }

      #expect(result.ready.dropLast().allSatisfy { !$0 })
      #expect(result.ready.last == true)
      #expect(result.scheduled)
    }
  }

  @Test func aStatusLineLikeTheFooterClosesTheCardOnlyAtTheLimit() throws {
    let limit = StartupDialogWatch.lonePartChecks
    for (checks, open) in [(limit - 1, true), (limit, false)] {
      try withService { service, _ in
        let stays = try Self.cardStaysOpen(service, after: Array(repeating: Self.statusLineScreen, count: checks))

        #expect(stays == open)
      }
    }
  }

  /// The dialog under an old prompt box shows more than one part, however long it stays.
  @Test func theDialogUnderAPromptBoxKeepsTheCardPastTheLimit() throws {
    let screens = Self.unreadDialogs.prefix(3).map { Self.promptScreen + "\n" + $0 }
    for screen in screens {
      try withService { service, _ in
        let stays = try Self.cardStaysOpen(
          service, after: Array(repeating: screen, count: StartupDialogWatch.lonePartChecks + 1))

        #expect(stays)
      }
    }
  }

  @Test func aSightOfTheDialogStartsTheLonePartCountAgain() throws {
    try withService { service, _ in
      let almost = Array(repeating: Self.statusLineScreen, count: StartupDialogWatch.lonePartChecks - 1)

      let stays = try Self.cardStaysOpen(service, after: almost + [Self.dialogScreen()] + almost)

      #expect(stays)
    }
  }
}
