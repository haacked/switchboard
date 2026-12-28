import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let head = "abc123"
/// A reply that asks for decisions without a question mark, so only the model's summary says that it asks.
private let quietAsk = "Both caches pass the tests.\n\nTell me which cache to keep and how large it may grow."
private let stopId: Int64 = 2

/// A rule whose own card has a dismiss request, which leads the decisions of the turn's summary.
enum DismissedRule: String, CaseIterable, Sendable {
  case merge, review

  var state: AttentionState { self == .merge ? .readyToMerge : .needsYou }

  func pr() -> PullRequest {
    var pr = PullRequest(
      id: "PR_42", number: 42, url: "https://github.com/acme/widgets/pull/42", repo: "acme/widgets", head: "feature",
      headSha: head, reviewDecision: self == .merge ? .approved : .reviewRequired,
      verdicts:
        self == .merge
        ? [Review(author: "alice", state: "APPROVED", submittedAt: "2026-10-25T00:00:00Z", commit: head)] : [],
      checks: "SUCCESS", reviewRequests: [], trunkConfig: false, reviewDecisionRead: true, mergeQueue: false)
    pr.codeOwnerRequests = []
    pr.mergeDetails = MergeDetails()
    return pr
  }

  /// The request that the rule's card sends for its Acknowledge option.
  var dismissal: Request { dismissal(of: nil) }

  /// The dismissal that names the item with `ref`, or no item.
  func dismissal(of ref: String?) -> Request {
    Request(op: rawValue, args: ["session": "s1", "dismiss": true, "ref": ref.map(JSON.string) ?? .null])
  }
}

private let decisions = [1, 2].map {
  PendingDecision(
    number: $0, header: "Choice \($0)", question: "Which one?", options: [.init(label: "A"), .init(label: "B")])
}

extension Service {
  /// A session whose turn ended a minute ago with `quietAsk`. Its summary asks for two decisions, and `rule` leads.
  fileprivate func addDecisionsBehind(_ rule: DismissedRule) throws {
    try addRule(rule, decisions: true)
    let item = try shownItem("s1")
    try #require(item.source == .rule && item.askBehind, "\(item.source): \(item.title)")
  }

  /// A session whose turn ended a minute ago, and `rule` leads. With `decisions` the reply is `quietAsk`, and its
  /// summary asks for two decisions. Without, the reply asks nothing.
  fileprivate func addRule(_ rule: DismissedRule, decisions asks: Bool) throws {
    try addLive("s1", name: "s1")
    let t = nowMs() - 60_000
    let triage: JSON = [
      "stop": .number(Double(stopId)), "title": "Pick a cache and its size", "kind": "decision",
      "summary": "Both caches pass the tests.", "options": [], "decisions": try JSON(encoding: decisions),
    ]
    let reply = asks ? quietAsk : "Done."
    var events = [
      Event(session: "s1", t: t, kind: "UserPromptSubmit", data: ["prompt": "go"]),
      Event(id: stopId, session: "s1", t: t + 1, kind: "Stop", data: ["last_assistant_message": .string(reply)]),
      Event(session: "s1", t: t + 2, kind: "pr", data: ["pr": try JSON(encoding: rule.pr()), "comments": []]),
    ]
    if asks { events.append(Event(id: stopId + 1, session: "s1", t: t + 3, kind: "triage", data: triage)) }
    queue.sync { for e in events { entries["s1"]!.facts.apply(e) } }
    try #require(try shownItem("s1").source == .rule)
    try #require(queue.sync { summary("s1") }.state == rule.state)
  }

  /// Records the card that `sb summary set` writes, which offers two choices.
  fileprivate func writeCard() throws {
    let card: JSON = [
      "title": "Pick how to land it", "kind": "decision", "summary": "It needs a call.",
      "options": [
        ["label": "Squash", "action": "send", "message": "Squash it."],
        ["label": "Rebase", "action": "send", "message": "Rebase it."],
      ],
    ]
    try send(Request(op: "summary-set", args: ["session": "s1", "card": card]))
    try #require(try shownItem("s1").source == .session)
  }

  /// Queues a message that starts the session's next turn once the live cap has room.
  fileprivate func queueMessage() {
    queue.sync {
      entries["s1"]!.pending = [QueuedMessage(text: "Go on.", sent: nil)]
      entries["s1"]!.queuedSince = nowMs()
    }
  }

  fileprivate func count(of kind: String) throws -> Int {
    try queue.sync { try store.events(session: "s1", kinds: [kind]) }.count
  }

  fileprivate func send(_ request: Request) throws {
    let response = handleOnLargeStack(request)
    try #require(response.ok, "\(response.error ?? "")")
  }

  /// Asks the session a question about decision 1 of the list that it shows.
  fileprivate func askWhy() throws {
    let response = try answerToWhy()
    try #require(response.ok, "\(response.error ?? "")")
  }

  /// sbd's answer to a question about decision 1 of the list that the session shows.
  fileprivate func answerToWhy() throws -> Response {
    let ref = try #require(queue.sync { summary("s1") }.shownDecisions).ref
    return handleOnLargeStack(
      Request(op: "decision-ask", args: ["session": "s1", "number": 1, "text": "Why?", "ref": .string(ref)]))
  }

  /// Sends a request that must fail because the session shows another item than the request's.
  fileprivate func expectAnotherItem(_ request: Request, sourceLocation: SourceLocation = #_sourceLocation) {
    let response = handleOnLargeStack(request)
    #expect(
      response.error?.contains("has a new item since you looked") == true, "\(response.error ?? "no error")",
      sourceLocation: sourceLocation)
  }

  fileprivate var ack: Request { ack(of: nil) }

  fileprivate func ack(of ref: String?) -> Request {
    Request(op: "ack", args: ["session": "s1", "ref": ref.map(JSON.string) ?? .null])
  }

  fileprivate func acks() throws -> Int { try count(of: "ack") }
}

/// Requests on a session whose rule leads the decisions that the model's summary found in the turn's reply.
@Suite struct AskBehindRuleServiceTests {
  private func expectTheDecisions(_ service: Service, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let s = service.queue.sync { service.summary("s1") }
    #expect(s.state == .needsYou, "\(s.reason)", sourceLocation: sourceLocation)
    #expect(s.acknowledged != true, sourceLocation: sourceLocation)
    #expect(s.triage?.source == .summary, sourceLocation: sourceLocation)
    #expect(s.triage?.decisions.map(\.number) == [1, 2], sourceLocation: sourceLocation)
  }

  /// The request names no item, so it stands for the rule's own item. Only `ack` acknowledges the decisions that
  /// show after it.
  @Test(arguments: DismissedRule.allCases, [0, 1, 2])
  func aRepeatedDismissalOfTheRulesCardLeavesTheDecisions(_ rule: DismissedRule, _ repeats: Int) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)

      try service.send(rule.dismissal)
      for _ in 0..<repeats { service.expectAnotherItem(rule.dismissal) }

      try expectTheDecisions(service)
      #expect(try service.acks() == 1)
    }
  }

  /// After the recheck time the decisions' item offers the rule's dismissal beside them. A request that names no
  /// item stands for the rule's own item, which doesn't show.
  @Test(arguments: DismissedRule.allCases)
  func aDismissalAfterTheRecheckTimeLeavesTheDecisions(_ rule: DismissedRule) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)
      try service.send(rule.dismissal)
      try service.setAckTime("s1", nowMs() - RecheckSettings().acknowledgedMs)

      service.expectAnotherItem(rule.dismissal)

      try expectTheDecisions(service)
      #expect(try service.acks() == 1)
    }
  }

  @Test(arguments: DismissedRule.allCases)
  func anAckAfterTheDismissalCoversTheDecisions(_ rule: DismissedRule) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)
      try service.send(rule.dismissal)

      try service.send(service.ack)

      let s = service.queue.sync { service.summary("s1") }
      #expect(s.state == .waiting, "\(s.reason)")
      #expect(s.acknowledged == true)
      #expect(try service.acks() == 2)
    }
  }

  @Test(arguments: DismissedRule.allCases)
  func aDismissalAfterBothAcksRecordsNothing(_ rule: DismissedRule) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)
      try service.send(service.ack)
      try service.send(service.ack)

      try service.send(rule.dismissal)

      #expect(service.queue.sync { service.summary("s1") }.acknowledged == true)
      #expect(try service.acks() == 2)
    }
  }

  /// What the session shows when the user asks about a decision.
  enum Shown: String, CaseIterable, Sendable {
    case rule, askInPlaceOfTheRule, askBesideTheRule
  }

  /// `decision_asked` saves the verdict and the item that the decision list comes from.
  @Test(arguments: DismissedRule.allCases, Shown.allCases)
  func anAskAboutADecisionSavesTheItemThatShowsTheList(_ rule: DismissedRule, _ shown: Shown) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)
      if shown != .rule { try service.send(service.ack) }
      let now = nowMs() + (shown == .askBesideTheRule ? RecheckSettings().acknowledgedMs : 0)

      let verdict = service.queue.sync { service.verdictAtAsk("s1", now: now) }

      let facts = try #require(service.queue.sync { service.entries["s1"]?.facts })
      let item = try #require(Triage.item(facts, verdict, kind: .work))
      if shown == .rule {
        #expect(item.source == .rule)
        #expect(item.decisions.isEmpty)
      } else {
        #expect(item.source == .summary)
        #expect(item.decisions.map(\.number) == [1, 2])
      }
    }
  }

  /// The send records the exit of a stopped claude whose end the log lacks. That exit came before the question, so
  /// the question is still on its way.
  @Test func anAskAfterAnExitThatSbdHadNotRecordedStaysPending() throws {
    try withService { service, _ in
      try service.addDecisionsBehind(.review)
      try service.send(service.ack)
      service.queue.sync { service.entries["s1"]!.facts.lastLaunch = nowMs() - 30_000 }

      try service.askWhy()

      #expect(try service.count(of: SessionFacts.launchEndedEvent) == 1)
      let exchange = try #require(service.queue.sync { service.entries["s1"]?.facts.decisionList?.exchanges.last })
      #expect(exchange.pending)
      #expect(exchange.error == nil)
    }
  }

  /// The send records the exit of a crashed claude once, and the question waits for the next claude.
  @Test func anAskRightAfterACrashStaysPending() throws {
    try withService { service, _ in
      try service.addDecisionsBehind(.review)
      try service.send(service.ack)
      service.queue.sync {
        service.entries["s1"]!.facts.lastLaunch = nowMs() - 30_000
        service.entries["s1"]!.facts.live = true
      }

      try service.askWhy()

      #expect(try service.count(of: "exited") == 1)
      #expect(try service.count(of: SessionFacts.launchEndedEvent) == 0)
      let exchange = try #require(service.queue.sync { service.entries["s1"]?.facts.decisionList?.exchanges.last })
      #expect(exchange.pending)
      #expect(exchange.error == nil)
    }
  }

  /// The claude that the ask started exits before its SessionStart, and the tick starts another for the question,
  /// which still waits in the queue.
  @Test func aQuestionThatWaitsThroughAnEarlyExitStaysPending() throws {
    try withService { service, _ in
      try service.addDecisionsBehind(.review)
      try service.send(service.ack)
      try service.askWhy()
      try #require(try service.count(of: "started") + service.count(of: "resumed") == 1)

      let now = nowMs()
      service.queue.sync {
        service.entries["s1"]?.facts.lastLaunch = now - 60_000
        service.mac.snapshot.panes[service.paneName("s1", .claude)] = nil
        service.noteEarlyExit("s1", now: now)
        service.relaunchIfDue("s1", now: now + Service.relaunchRetryMs)
      }

      try #require(try service.count(of: "started") + service.count(of: "resumed") == 2)
      let e = try #require(service.queue.sync { service.entries["s1"] })
      let exchange = try #require(e.facts.decisionList?.exchanges.last)
      #expect(e.pending.count == 1)
      #expect(exchange.pending)
      #expect(exchange.error == nil)
    }
  }

  /// The claude that the ask started reports its SessionStart and crashes before the paste. The tick records the exit
  /// and starts another claude for the question, which still waits in the queue (#1205).
  @Test func aQuestionThatWaitsThroughACrashStaysPending() throws {
    try withService { service, _ in
      try service.addDecisionsBehind(.review)
      try service.send(service.ack)
      try service.askWhy()

      try #require(try service.count(of: "started") + service.count(of: "resumed") == 1)

      let now = nowMs()
      service.queue.sync {
        service.record("s1", "SessionStart", ["source": "resume"])
        service.mac.snapshot.panes[service.paneName("s1", .claude)] = nil
        service.noteExit("s1", now: now)
        service.relaunchIfDue("s1", now: now + Service.relaunchRetryMs)
      }

      #expect(try service.count(of: "exited") == 1)
      #expect(try service.count(of: "started") + service.count(of: "resumed") == 2)
      let e = try #require(service.queue.sync { service.entries["s1"] })
      let exchange = try #require(e.facts.decisionList?.exchanges.last)
      #expect(e.pending.count == 1)
      #expect(exchange.pending)
      #expect(exchange.error == nil)
    }
  }

  /// What the dead Claude pane of the session's last launch shows.
  enum DeadScreen: String, CaseIterable, Sendable {
    case codeModeRefusal, noRefusal

    var text: String {
      let refusal = "This session was started in Code Mode (experimental), which is off, so it can't be resumed.\n\n"
      return (self == .codeModeRefusal ? refusal : "") + Service.stoppedPaneMessage + "\n"
    }
  }

  /// claude refused a resume and never read its prompt, and sbd has not read the dead pane yet. The send reads the pane
  /// and puts that prompt back in the queue. A question would go behind it, and its turn makes the list stale.
  @Test(arguments: DeadScreen.allCases)
  func anAskBehindTheUnreadPromptOfADeadLaunchIsRefused(_ screen: DeadScreen) throws {
    let folder = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    try screen.text.write(toFile: "\(folder)/screen", atomically: true, encoding: .utf8)
    let tmux = "\(folder)/tmux"
    try "#!/bin/sh\ncase \" $* \" in *\" capture-pane \"*) cat \(shellQuote("\(folder)/screen")) ;; esac\n"
      .write(toFile: tmux, atomically: true, encoding: .utf8)
    chmod(tmux, 0o755)
    try withService(config: ["tmux": .string(tmux)]) { service, _ in
      try service.addDecisionsBehind(.review)
      try service.send(service.ack)
      service.queue.sync {
        service.entries["s1"]!.facts.lastLaunch = nowMs() - 30_000
        service.entries["s1"]!.facts.lastResumeTrigger = .send
        service.entries["s1"]!.facts.lastLaunchPrompt = "Go on."
      }

      let response = try service.answerToWhy()

      let exchanges = service.queue.sync { service.entries["s1"]?.facts.decisionList?.exchanges ?? [] }
      switch screen {
      case .codeModeRefusal:
        #expect(response.error?.contains("is working; ask when it stops") == true, "\(response)")
        #expect(try service.count(of: "decision_asked") == 0)
        #expect(exchanges.isEmpty)
        // The refusal keeps the prompt for the next claude.
        #expect(try service.count(of: "code_mode_refused") == 1)
        #expect(service.queue.sync { service.entries["s1"]?.pending.map(\.text) } == ["Go on."])
      case .noRefusal:
        #expect(response.ok, "\(response.error ?? "")")
        #expect(exchanges.map(\.pending) == [true])
        #expect(service.queue.sync { service.entries["s1"]?.pending.count } == 1)
      }
    }
  }

  /// Records what `decision-ask` and the start of its clarifying turn record.
  private func startClarifying(_ service: Service) throws {
    let list = try #require(service.queue.sync { service.summary("s1") }.shownDecisions)
    let verdict = service.queue.sync { service.verdictAtAsk("s1", now: nowMs()) }
    let facts = try #require(service.queue.sync { service.entries["s1"]?.facts })
    let item = try #require(Triage.item(facts, verdict, kind: .work))
    let message = "About decision 1: Why?"
    let ask = DecisionAsk(
      ref: list.ref, number: 1, askId: "q1", text: "Why?", message: message,
      verdict: service.queue.sync { service.savedVerdict("s1", verdict, now: nowMs()) }, item: item)

    try service.queue.sync {
      try service.recordStored(
        "s1", "decisions_opened", ["decisions": try JSON(encoding: list.decisions), "ref": .string(list.ref)])
      try service.recordStored("s1", "decision_asked", try JSON(encoding: ask))
      try service.recordStored("s1", "UserPromptSubmit", ["prompt": .string(message)])
    }
  }

  /// The clarifying turn keeps the decisions that the user asked about. sbd's own waits and
  /// merges keep reading the rule's state.
  @Test(arguments: DismissedRule.allCases)
  func theHoldOfAnAskKeepsTheDecisionsThatShowedInPlaceOfTheRule(_ rule: DismissedRule) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)
      try service.send(service.ack)
      try startClarifying(service)

      let s = service.queue.sync { service.summary("s1") }
      #expect(s.state == .needsYou, "\(s.state): \(s.reason)")
      let e = service.queue.sync { service.entries["s1"]! }
      #expect(service.queue.sync { service.evaluate(e.session, e.facts, now: nowMs()) }.state == rule.state)
      #expect(s.triage?.title == "Pick a cache and its size")
      #expect(s.triage?.decisions.map(\.number) == [1, 2])
      #expect(s.triage?.options.contains { $0.action == .merge } != true)
    }
  }

  @Test(arguments: DismissedRule.allCases)
  func aDismissalDuringTheClarifyingTurnLeavesTheDecisions(_ rule: DismissedRule) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)
      try service.send(rule.dismissal)
      try startClarifying(service)

      // No review rule leads during the hold, so the review card's request fails before sbd compares the items.
      #expect(!service.handleOnLargeStack(rule.dismissal).ok)

      try expectTheDecisions(service)
      #expect(try service.acks() == 1)
    }
  }

  /// An `ack` after the last hook must not stand for the time of a reply that only the transcript has.
  @Test func aReconcileRecordsTheTranscriptsOwnTime() throws {
    try withService { service, _ in
      try service.addDecisionsBehind(.merge)
      try service.send(service.ack)
      let written = nowMs() - 30_000

      service.queue.sync {
        service.applyTail(TranscriptTail(lastReply: "Want me to push?", lastActivity: written), to: "s1", offset: 0)
      }

      let facts = try #require(service.queue.sync { service.entries["s1"]?.facts })
      #expect(facts.lastReply == "Want me to push?")
      #expect(facts.lastActivityBesidesAck == written)
      #expect(facts.lastActivity > written)
    }
  }

  /// The retried request names no item, so it stands for the rule's own item, which the card replaced.
  @Test(arguments: DismissedRule.allCases, [true, false])
  func aDismissalAfterANewCardLeavesTheCard(_ rule: DismissedRule, _ decisionsBehind: Bool) throws {
    try withService { service, _ in
      try service.addRule(rule, decisions: decisionsBehind)
      try service.send(rule.dismissal)
      try service.writeCard()

      service.expectAnotherItem(rule.dismissal)

      let s = service.queue.sync { service.summary("s1") }
      #expect(s.state == rule.state, "\(s.state): \(s.reason)")
      #expect(s.acknowledged != true)
      #expect(s.triage?.source == .session)
      #expect(try service.acks() == 1)
    }
  }

  /// The session's card shows the rule beside it, and a request that names no item stands for the rule's own item.
  @Test(arguments: DismissedRule.allCases, [true, false])
  func aFirstDismissalBehindACardAcknowledgesOnlyTheItemItNames(_ rule: DismissedRule, _ named: Bool) throws {
    try withService { service, _ in
      try service.addRule(rule, decisions: false)
      try service.writeCard()

      if named {
        try service.send(rule.dismissal(of: try service.shownItem("s1").ref))
      } else {
        service.expectAnotherItem(rule.dismissal)
      }

      #expect((service.queue.sync { service.summary("s1") }.acknowledged == true) == named)
      #expect(try service.acks() == (named ? 1 : 0))
    }
  }

  private func expectARefusalBehindAQueuedMessage(_ rule: DismissedRule, dismissal: Bool) throws {
    try withService { service, _ in
      try service.addRule(rule, decisions: false)
      service.queueMessage()
      try #require(service.queue.sync { service.summary("s1") }.state == .waiting)

      let response = service.handleOnLargeStack(dismissal ? rule.dismissal : service.ack)

      #expect(response.error?.contains("isn't in the Inbox") == true, "\(response.error ?? "no error")")
      #expect(try service.acks() == 0)
    }
  }

  /// A queued message is about to start a turn, so the session shows no item.
  @Test(arguments: DismissedRule.allCases)
  func sbdRefusesToAcknowledgeBehindAQueuedMessage(_ rule: DismissedRule) throws {
    try expectARefusalBehindAQueuedMessage(rule, dismissal: false)
  }

  @Test(arguments: DismissedRule.allCases)
  func sbdRefusesADismissalBehindAQueuedMessage(_ rule: DismissedRule) throws {
    try expectARefusalBehindAQueuedMessage(rule, dismissal: true)
  }

  /// The times of a transcript's last line, against the last activity besides the `ack` that follows both.
  enum TailTime: String, CaseIterable, Sendable {
    case afterTheLastActivity, atTheLastActivity, beforeTheLastActivity

    var offset: Int64 {
      switch self {
      case .afterTheLastActivity: 10_000
      case .atTheLastActivity: 0
      case .beforeTheLastActivity: -10_000
      }
    }
  }

  /// A turn whose hooks sbd missed can repeat the last reply's text, so only the transcript's time tells of it.
  @Test(arguments: TailTime.allCases)
  func aReconcileOfARepeatedReplyCountsFromTheLastActivityBesidesTheAck(_ time: TailTime) throws {
    try withService { service, _ in
      try service.addRule(.merge, decisions: false)
      try service.send(service.ack)
      let before = try #require(service.queue.sync { service.entries["s1"]?.facts })
      try #require(before.lastActivity > before.lastActivityBesidesAck + TailTime.afterTheLastActivity.offset)
      let written = before.lastActivityBesidesAck + time.offset
      let tail = TranscriptTail(lastReply: "Done.", lastActivity: written)

      service.queue.sync { service.applyTail(tail, to: "s1", offset: 0) }

      let facts = try #require(service.queue.sync { service.entries["s1"]?.facts })
      let newer = time == .afterTheLastActivity
      #expect(try service.count(of: "reconciled") == (newer ? 1 : 0))
      #expect(facts.lastActivityBesidesAck == (newer ? written : before.lastActivityBesidesAck))
      #expect(facts.lastActivity == before.lastActivity)
    }
  }

  @Test func aSecondReconcileOfTheSameTailRecordsNothing() throws {
    try withService { service, _ in
      try service.addRule(.merge, decisions: false)
      try service.send(service.ack)
      let last = try #require(service.queue.sync { service.entries["s1"]?.facts.lastActivityBesidesAck })
      let tail = TranscriptTail(lastReply: "Done.", lastActivity: last + 10_000)

      for _ in 1...2 { service.queue.sync { service.applyTail(tail, to: "s1", offset: 0) } }

      #expect(try service.count(of: "reconciled") == 1)
    }
  }

  /// The decisions' item offers the rule's dismissal beside them, and its click names that item.
  @Test(arguments: DismissedRule.allCases)
  func aDismissalThatNamesTheDecisionsItemCoversThem(_ rule: DismissedRule) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)
      try service.send(rule.dismissal)
      try service.setAckTime("s1", nowMs() - RecheckSettings().acknowledgedMs)
      let ref = try service.shownItem("s1").ref

      try service.send(rule.dismissal(of: ref))

      let s = service.queue.sync { service.summary("s1") }
      #expect(s.state == .waiting, "\(s.state): \(s.reason)")
      #expect(s.acknowledged == true)
      #expect(try service.acks() == 2)
    }
  }

  /// sbd refuses a request that names an item that no longer shows.
  @Test(arguments: DismissedRule.allCases, [true, false])
  func sbdRefusesAnAckOfAnItemThatNoLongerShows(_ rule: DismissedRule, _ dismissal: Bool) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)

      service.expectAnotherItem(dismissal ? rule.dismissal(of: "stop:1") : service.ack(of: "stop:1"))

      #expect(service.queue.sync { service.summary("s1") }.state == rule.state)
      #expect(try service.acks() == 0)
    }
  }

  @Test(arguments: DismissedRule.allCases, [true, false])
  func anAckThatNamesTheShownItemAcknowledgesIt(_ rule: DismissedRule, _ dismissal: Bool) throws {
    try withService { service, _ in
      try service.addRule(rule, decisions: false)
      let ref = try service.shownItem("s1").ref

      try service.send(dismissal ? rule.dismissal(of: ref) : service.ack(of: ref))

      #expect(service.queue.sync { service.summary("s1") }.acknowledged == true)
      #expect(try service.acks() == 1)
    }
  }

  /// The rule's own item comes back after the recheck time, and a request that names no item stands for it.
  @Test(arguments: DismissedRule.allCases)
  func aDismissalOfTheRuleThatCameBackAcknowledgesItAgain(_ rule: DismissedRule) throws {
    try withService { service, _ in
      try service.addRule(rule, decisions: false)
      try service.send(rule.dismissal)
      try service.setAckTime("s1", nowMs() - RecheckSettings().acknowledgedMs)
      try #require(service.queue.sync { service.summary("s1") }.state == rule.state)

      try service.send(rule.dismissal)

      #expect(service.queue.sync { service.summary("s1") }.acknowledged == true)
      #expect(try service.acks() == 2)
    }
  }

  /// A project chat's reply gives no Inbox item, so its acknowledgment names none.
  @Test func anAckOfAChatThatShowsNoItemNamesNoItem() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      let t = nowMs() - 60_000
      let events = [
        Event(session: "s1", t: t, kind: "UserPromptSubmit", data: ["prompt": "go"]),
        Event(
          id: stopId, session: "s1", t: t + 1, kind: "Stop",
          data: ["last_assistant_message": "Which cache do you want?"]),
      ]
      service.queue.sync {
        service.entries["s1"]!.session.chat = "g1"
        for e in events { service.entries["s1"]!.facts.apply(e) }
      }
      let before = service.queue.sync { service.summary("s1") }
      try #require(before.state == .needsYou && before.triage == nil, "\(before.state): \(before.reason)")

      try service.send(service.ack)

      let ack = try #require(service.queue.sync { service.entries["s1"]?.facts.acknowledgment })
      #expect(ack.item == nil)
      #expect(service.queue.sync { service.summary("s1") }.acknowledged == true)
    }
  }
}
