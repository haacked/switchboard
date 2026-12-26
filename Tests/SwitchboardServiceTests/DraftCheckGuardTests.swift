import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let cardRef = "summary:2"
private let newCardRef = "summary:6"
private let changed = "s1 has a new item since you looked. Look again"

/// `draft-check` acts only on a draft of the card that the caller saw (#1112).
@Suite(.timeLimit(.minutes(1))) struct DraftCheckGuardTests {
  /// What gives the draft something to check.
  enum Work: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case unresolvedComment, unknownPost

    var testDescription: String { rawValue }
  }

  /// Puts a card at `newCardRef` whose draft 1 has `work`, as when the session writes it just before the click.
  private static func writeNewCard(_ service: Service, _ work: Work) throws {
    // `ghWithReply` lists a reply with this text.
    let text = "Good catch, fixed."
    let card = TriageSummary(
      title: "Post the new reply", kind: .decision, summary: "Drafted another reply to ann.",
      drafts: [TriageDraft(label: "Reply to ann", text: text, replyTo: draftTarget.url)])
    let target: TargetResult = work == .unresolvedComment ? .failed("gh had no network") : .resolved(draftTarget)
    var events: [(String, JSON)] = [
      ("summary", try JSON(encoding: card)),
      (DraftReplies.targetEvent, try DraftReplies.targetData(ref: newCardRef, number: 1, target)),
    ]
    if work == .unknownPost {
      let attempt = PostAttempt(
        ref: newCardRef, number: 1, target: draftTarget, text: text, draftText: text, label: "Reply to ann",
        outcome: .posting)
      events.append((DraftReplies.postingEvent, try attempt.eventData()))
      events.append((DraftReplies.unknownEvent, attempt.outcomeData(error: "the connection broke")))
    }
    let now = nowMs()
    service.queue.sync {
      for (i, event) in events.enumerated() {
        service.entries["s1"]!.facts.apply(
          Event(id: Int64(6 + i), session: "s1", t: now, kind: event.0, data: event.1))
      }
    }
    try #require(try service.shownItem("s1").ref == newCardRef)
  }

  /// The calls that a check makes. sbd also reads the PR for its brief.
  private static func checkCalls(_ home: Home) -> [String] {
    ghCalls(home).filter {
      $0.hasPrefix("api user ") || $0.hasPrefix("api --paginate ") || $0.contains("/pulls/comments/")
    }
  }

  @Test(arguments: Work.allCases) func aCheckOfAnOlderCardLeavesTheNewCardsDraft(_ work: Work) throws {
    try withSessions(gh: ghWithReply) { service, home in
      try Self.writeNewCard(service, work)
      let before = try service.shownItem("s1").drafts

      let response = BlockedCardDraftsTests.check(service, ref: cardRef)

      #expect(response.error == changed)
      #expect(Self.checkCalls(home).isEmpty, "\(ghCalls(home))")
      #expect(try service.shownItem("s1").drafts == before)
      #expect(try service.store.events(session: "s1").isEmpty)
    }
  }

  @Test(arguments: Work.allCases) func aCheckWithoutARefIsRefused(_ work: Work) throws {
    try withSessions(gh: ghWithReply) { service, home in
      try Self.writeNewCard(service, work)

      let response = BlockedCardDraftsTests.check(service, ref: nil)

      #expect(response.error == "name the item that you looked at by its ref")
      #expect(Self.checkCalls(home).isEmpty, "\(ghCalls(home))")
      #expect(try service.store.events(session: "s1").isEmpty)
    }
  }

  @Test(arguments: Work.allCases) func aCheckOfTheShownCardRuns(_ work: Work) throws {
    try withSessions(gh: ghWithReply) { service, _ in
      try Self.writeNewCard(service, work)

      let response = BlockedCardDraftsTests.check(service, ref: newCardRef)

      #expect(response.ok, "\(response.error ?? "")")
      let expected = work == .unknownPost ? BlockedCardDraftsTests.posted : .ready(draftTarget)
      #expect(try service.shownItem("s1").drafts.first?.post == expected)
    }
  }

  /// The drafts belong to the card that the block hides, so the blocking item's own ref names no draft.
  @Test func aCheckThatNamesTheBlockingItemIsRefused() throws {
    try withSessions(gh: ghWithReply, target: .failed("gh had no network")) { service, home in
      try BlockedCardDraftsTests.block(service)
      let ref = try service.shownItem("s1").ref
      try #require(ref != cardRef)

      let response = BlockedCardDraftsTests.check(service, ref: ref)

      #expect(response.error == changed)
      #expect(Self.checkCalls(home).isEmpty, "\(ghCalls(home))")
    }
  }
}
