import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A paused session leaves the Inbox, the counts, and the notifications, and a woken one comes back to each of them.
@MainActor
@Suite struct BoardModelPauseWake {
  /// Session "a", paused, as sbd's summary shows it. It is hidden when `woke` is nil.
  func paused(woke: String?) -> SessionSummary {
    pausedItem("a", state: woke == nil ? .waiting : .needsYou, woke: woke)
  }

  @Test func pausingHidesTheItemAndAWakeBringsItBackWithANotification() {
    let model = appliedModel([needsItem("a", state: .needsYou)])

    let hidden = paused(woke: nil)
    #expect(model.sessionsToNotify([hidden]).isEmpty)
    model.apply(.success([hidden]), followups: nil)
    #expect(model.needsUser.isEmpty)
    #expect(model.triage.isEmpty)

    let woken = paused(woke: "CI failed")
    #expect(model.sessionsToNotify([woken]).map(\.id) == ["a"])
    model.apply(.success([woken]), followups: nil)
    #expect(model.needsUser.map(\.id) == ["a"])
    #expect(model.triage.map(\.id) == ["a"])
    #expect(woken.inboxTitle.hasSuffix("(paused, woke: CI failed)"))
  }

  /// The end of the pause puts the item back in the Inbox by the user's own click.
  @Test func resumeDoesNotNotifyAboutTheRestoredItem() async throws {
    let model = appliedModel([paused(woke: nil)])
    let restored = needsItem("a", state: .needsYou)
    let reply = try JSON(encoding: restored)
    model.send = { _, _ in reply }
    try #require(model.sessionsToNotify([restored]).map(\.id) == ["a"])

    model.resume("a")
    await settle { model.sessionsToNotify([restored]).isEmpty }

    #expect(model.sessionsToNotify([restored]).isEmpty)
  }

  /// `woke` is nil for a session that stays hidden.
  @Test(arguments: [nil, "CI failed"])
  func aPausedSessionThatDoesNotChangeDoesNotNotify(_ woke: String?) {
    let model = appliedModel([paused(woke: woke)])

    #expect(model.sessionsToNotify([paused(woke: woke)]).isEmpty)
  }
}
