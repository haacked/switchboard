import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let head = "abc123"

private func readyToMergePR() -> PullRequest {
  var pr = PullRequest(
    id: "PR_42", number: 42, url: "https://github.com/acme/widgets/pull/42", repo: "acme/widgets", head: "feature",
    headSha: head, reviewDecision: .approved,
    verdicts: [Review(author: "alice", state: "APPROVED", submittedAt: "2026-10-25T00:00:00Z", commit: head)],
    checks: "SUCCESS", reviewRequests: [], trunkConfig: false, reviewDecisionRead: true, mergeQueue: false)
  pr.codeOwnerRequests = []
  pr.mergeDetails = MergeDetails()
  return pr
}

private func event(_ kind: String, _ t: Int64, _ fields: [String: JSON] = [:]) -> Event {
  Event(session: "s1", t: t, kind: kind, data: .object(fields))
}

private func stop(_ t: Int64, _ reply: String) -> Event {
  event("Stop", t, ["last_assistant_message": .string(reply)])
}

extension Service {
  fileprivate func apply(_ events: [Event], to id: String) {
    queue.sync { for e in events { entries[id]!.facts.apply(e) } }
  }
}

/// Runs `body` with the item of the session's own card, whose send options are label and message pairs, beside the
/// PR's rule. The session pauses when its turn ends, so sbd queues each message.
private func withQueuedCard(
  _ pr: PullRequest, _ options: [(String, String)], multiSelect: Bool, _ body: (Service, TriageItem) throws -> Void
) throws {
  try withService { service, _ in
    try service.addLive("s1", name: "s1")
    service.apply(
      [
        event("UserPromptSubmit", 1, ["prompt": "go"]), stop(2, "I found two bugs."),
        event("pr", 3, ["pr": try JSON(encoding: pr), "comments": []]),
      ], to: "s1")
    let card: JSON = [
      "summary": "It asks what to fix.", "multiSelect": .bool(multiSelect),
      "options": .array(options.map { ["label": .string($0), "action": "send", "message": .string($1)] }),
    ]
    let set = service.handleOnLargeStack(Request(op: "summary-set", args: ["session": "s1", "card": card]))
    try #require(set.ok, "\(set.error ?? "")")
    service.queue.sync { service.entries["s1"]?.session.atTurnEnd = Box(.pause(pauseOf(), requested: 1_000)) }
    try body(service, try service.shownItem("s1"))
  }
}

private func sentTexts(_ service: Service) throws -> [String?] {
  try service.store.events(session: "s1", kinds: ["sent"]).map { $0.data["text"]?.string }
}

private func expectStale(_ response: Response, _ service: Service) throws {
  #expect(!response.ok)
  #expect(
    response.error?.contains("s1 has a new item since you looked. Look again") == true,
    "\(response.error ?? "answered")")
  #expect(try sentTexts(service) == [])
}

@Suite struct StaleReplyAskChoiceTests {
  /// The card shows Yes, No, Merge #42, and Acknowledge. A later Stop that asks nothing leaves Merge first, so the
  /// still-shown Yes would send option 1 to Merge.
  @Test func aChoiceMadeAgainstTheAskIsRefusedOnceTheAskIsGone() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      service.apply(
        [
          event("UserPromptSubmit", 1, ["prompt": "go"]), stop(2, "I pushed the fix.\n\nWant me to push the tag too?"),
          event("pr", 3, ["pr": try JSON(encoding: readyToMergePR()), "comments": []]),
        ], to: "s1")
      let shown = try service.shownItem("s1")
      try #require(shown.source == .fallback, "\(shown.source)")
      try #require(
        shown.options.map(\.label) == ["Yes", "No", "Merge #42", "Acknowledge"], "\(shown.options.map(\.label))")

      service.apply([event("UserPromptSubmit", 4, ["prompt": "go on"]), stop(5, "Done.")], to: "s1")
      let now = try service.shownItem("s1")
      try #require(now.options.map(\.label) == ["Merge #42", "Acknowledge"], "\(now.options.map(\.label))")

      let response = service.handleOnLargeStack(
        Request(op: "choose", args: ["session": "s1", "ref": .string(shown.ref), "option": "1"]))

      #expect(!response.ok)
      #expect(response.error?.contains("new item since you looked") == true, "\(response.error ?? "answered")")
    }
  }

  @Test func aChoiceMadeAgainstTheItemWithoutAnAskIsRefusedOnceTheAskAppears() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      service.apply(
        [
          event("UserPromptSubmit", 1, ["prompt": "go"]), stop(2, "Done."),
          event("pr", 3, ["pr": try JSON(encoding: readyToMergePR()), "comments": []]),
        ], to: "s1")
      let shown = try service.shownItem("s1")

      service.apply(
        [event("UserPromptSubmit", 4, ["prompt": "go on"]), stop(5, "Pushed.\n\nWant me to push the tag too?")],
        to: "s1")
      try #require(try service.shownItem("s1").options.first?.label == "Yes")

      let response = service.handleOnLargeStack(
        Request(op: "choose", args: ["session": "s1", "ref": .string(shown.ref), "option": "1"]))

      #expect(!response.ok)
    }
  }

  @Test func theSameAskKeepsTheSameRef() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      service.apply(
        [
          event("UserPromptSubmit", 1, ["prompt": "go"]), stop(2, "Pushed.\n\nWant me to push the tag too?"),
          event("pr", 3, ["pr": try JSON(encoding: readyToMergePR()), "comments": []]),
        ], to: "s1")
      let first = try service.shownItem("s1")

      let second = try service.shownItem("s1")

      #expect(first.ref == second.ref)
    }
  }
}

extension StaleReplyAskChoiceTests {
  /// The ref names the Stop, so a poll that resolves the conflict beside the question keeps it. The conflict's
  /// Merge main was option 1, and the poll puts Merge #42 there.
  @Test func aChoiceOfARuleBesideTheAskIsRefusedOnceAnotherRuleTakesItsPlace() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      var conflicting = readyToMergePR()
      conflicting.mergeable = .conflicting
      service.apply(
        [
          event("UserPromptSubmit", 1, ["prompt": "go"]), stop(2, "I compared both.\n\nWhich database should I use?"),
          event("pr", 3, ["pr": try JSON(encoding: conflicting), "comments": []]),
        ], to: "s1")
      let shown = try service.shownItem("s1")
      try #require(shown.options.first?.action == .send, "\(shown.options.map(\.label))")

      service.apply([event("pr", 4, ["pr": try JSON(encoding: readyToMergePR()), "comments": []])], to: "s1")
      let now = try service.shownItem("s1")
      try #require(now.ref == shown.ref)
      try #require(now.options.first?.action == .merge, "\(now.options.map(\.label))")

      let response = service.handleOnLargeStack(
        Request(op: "choose", args: ["session": "s1", "ref": .string(shown.ref), "option": "1", "action": "send"]))

      #expect(!response.ok)
      #expect(response.error?.contains("new item since you looked") == true, "\(response.error ?? "answered")")
      // Two options can share an action, so the label names the one that the user clicked.
      let label = try #require(shown.options.first?.label)
      let sameAction = service.handleOnLargeStack(
        Request(
          op: "choose",
          args: ["session": "s1", "ref": .string(shown.ref), "option": "1", "action": "merge", "label": .string(label)])
      )
      #expect(!sameAction.ok)
      #expect(sameAction.error?.contains("new item since you looked") == true, "\(sameAction.error ?? "answered")")
    }
  }
}

/// What a poll puts in place of the conflict's Merge main, which is option 3 of the card.
enum ThirdOption: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case tickable, clickedAlone, gone

  var pr: PullRequest {
    var pr = readyToMergePR()
    switch self {
    case .tickable: pr.checks = "FAILURE"
    case .clickedAlone: break
    case .gone: pr.base = "release"
    }
    return pr
  }

  var label: String? {
    switch self {
    case .tickable: "Fix the checks"
    case .clickedAlone: "Merge #42"
    case .gone: nil
    }
  }
}

/// The options and labels of a multi-select choice.
struct Picks: Sendable {
  var options: [String]
  var labels: JSON
}

/// A multi-select card holds its own two options, then the PR rule's. A poll replaces the rule's under the same ref.
@Suite struct MultiSelectStaleReplyAskChoiceTests {
  private static let ownOptions = ["Fix item 3", "Fix item 5"]

  /// Runs `body` with the item of a card whose option 3 is Merge main.
  private static func withCard(options: [String] = ownOptions, _ body: (Service, TriageItem) throws -> Void) throws {
    var conflicting = readyToMergePR()
    conflicting.mergeable = .conflicting
    try withQueuedCard(conflicting, options.map { ($0, "\($0).") }, multiSelect: true) { service, shown in
      try #require(shown.options.map(\.label) == options + ["Merge main"], "\(shown.options.map(\.label))")
      try #require(shown.options.allSatisfy(shown.isTickable))
      try body(service, shown)
    }
  }

  private static func replaceThirdOption(_ service: Service, _ shown: TriageItem, with third: ThirdOption) throws {
    service.apply([event("pr", 4, ["pr": try JSON(encoding: third.pr), "comments": []])], to: "s1")
    let now = try service.shownItem("s1")
    try #require(now.ref == shown.ref)
    try #require(now.options.dropFirst(2).first?.label == third.label, "\(now.options.map(\.label))")
    if let option = now.options.dropFirst(2).first {
      try #require(now.isTickable(option) == (third == .tickable))
    }
  }

  private static func choose(_ service: Service, _ shown: TriageItem, _ options: [String], labels: JSON?) -> Response {
    var args: [String: JSON] = [
      "session": "s1", "ref": .string(shown.ref), "options": .array(options.map(JSON.string)),
    ]
    if let labels { args["labels"] = labels }
    return service.handleOnLargeStack(Request(op: "choose", args: .object(args)))
  }

  @Test(
    arguments: ThirdOption.allCases,
    [
      Named("in order", Picks(options: ["1", "3"], labels: ["Fix item 3", "Merge main"])),
      Named("out of order", Picks(options: ["3", "1"], labels: ["Merge main", "Fix item 3"])),
      Named("by label", Picks(options: ["1", "Merge main"], labels: ["Fix item 3", "Merge main"])),
    ])
  func aChoiceOfAReplacedOptionIsRefused(_ third: ThirdOption, _ picks: Named<Picks>) throws {
    try Self.withCard { service, shown in
      try Self.replaceThirdOption(service, shown, with: third)

      let response = Self.choose(service, shown, picks.value.options, labels: picks.value.labels)

      try expectStale(response, service)
    }
  }

  @Test func labelsInAnotherOrderThanTheirOptionsAreRefused() throws {
    try Self.withCard { service, shown in
      let response = Self.choose(service, shown, ["2", "1"], labels: ["Fix item 3", "Fix item 5"])

      try expectStale(response, service)
    }
  }

  @Test(arguments: [
    Named<JSON>("a string", "Fix item 3"), Named<JSON>("null", .null),
    Named<JSON>("a number in the list", ["Fix item 3", 5]),
    Named<JSON>("too few", ["Fix item 3"]), Named<JSON>("too many", ["Fix item 3", "Fix item 5", "Merge main"]),
    Named<JSON>("none", []),
  ])
  func malformedLabelsAreRefusedWithTheirOwnError(_ labels: Named<JSON>) throws {
    try Self.withCard { service, shown in
      let response = Self.choose(service, shown, ["1", "2"], labels: labels.value)
      let sent = try sentTexts(service)

      #expect(!response.ok)
      #expect(response.error?.contains("labels") == true, "\(response.error ?? "answered")")
      #expect(response.error?.contains("new item since you looked") != true, "\(response.error ?? "answered")")
      #expect(sent == [])
    }
  }

  @Test(arguments: [
    Named("in order", Picks(options: ["1", "2"], labels: ["Fix item 3", "Fix item 5"])),
    Named("out of order", Picks(options: ["2", "1"], labels: ["Fix item 5", "Fix item 3"])),
    Named("a repeated key", Picks(options: ["1", "2", "1"], labels: ["Fix item 3", "Fix item 5", "Fix item 3"])),
    Named("a key that is a label", Picks(options: ["fix item 3", "2"], labels: ["Fix item 3", "Fix item 5"])),
  ])
  func matchingLabelsSendOneMessage(_ picks: Named<Picks>) throws {
    try Self.withCard { service, shown in
      let response = Self.choose(service, shown, picks.value.options, labels: picks.value.labels)
      let sent = try sentTexts(service)

      #expect(response.ok, "\(response.error ?? "")")
      #expect(sent == ["- Fix item 3.\n- Fix item 5."])
    }
  }

  @Test func matchingLabelsOfTwoIdenticalOptionsAreAccepted() throws {
    try Self.withCard(options: ["Fix item 3", "Fix item 3"]) { service, shown in
      let response = Self.choose(service, shown, ["1", "2"], labels: ["Fix item 3", "Fix item 3"])
      let sent = try sentTexts(service)

      #expect(response.ok, "\(response.error ?? "")")
      #expect(sent == ["Fix item 3."])
    }
  }

  @Test func anUnchangedOptionIsAcceptedAfterAnotherIsReplaced() throws {
    try Self.withCard { service, shown in
      try Self.replaceThirdOption(service, shown, with: .tickable)

      let response = Self.choose(service, shown, ["1", "2"], labels: ["Fix item 3", "Fix item 5"])
      let sent = try sentTexts(service)

      #expect(response.ok, "\(response.error ?? "")")
      #expect(sent == ["- Fix item 3.\n- Fix item 5."])
    }
  }

  @Test func anOlderClientThatSendsNoLabelsPicksWhatTheNumbersNameNow() throws {
    try Self.withCard { service, shown in
      try Self.replaceThirdOption(service, shown, with: .tickable)

      let response = Self.choose(service, shown, ["1", "3"], labels: nil)
      let sent = try sentTexts(service)

      #expect(response.ok, "\(response.error ?? "")")
      #expect(sent == ["- Fix item 3.\n- Fix the failing checks on #42."])
    }
  }
}

/// A card holds its own option Fix item 3, then a PR rule's Fix the checks. A poll swaps the rule for failed Depot CI
/// for the rule for failed GitHub checks, which has the same label and action and another message (#1107).
@Suite struct ChangedMessageChoiceTests {
  static let own = "Fix item 3."
  static let githubMessage = "Fix the failing checks on #42."

  /// Whether the user clicks an option alone or submits it as a pick of a multi-select card.
  enum Way: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case clicked, picked

    var testDescription: String { rawValue }
  }

  private static func failingPR(onDepot: Bool) -> PullRequest {
    var pr = readyToMergePR()
    pr.checks = "FAILURE"
    if onDepot { pr.depot = sampleDepot(headSha: head, errors: ["ci.yml doesn't compile"]) }
    return pr
  }

  private static func withCard(_ way: Way, _ body: (Service, TriageItem) throws -> Void) throws {
    try withQueuedCard(failingPR(onDepot: true), [("Fix item 3", own)], multiSelect: way == .picked) { service, shown in
      try #require(shown.options.prefix(2).map(\.label) == ["Fix item 3", "Fix the checks"], "\(shown.options)")
      try #require(shown.options[1].message?.contains("Depot CI") == true, "\(shown.options)")
      try body(service, shown)
    }
  }

  private static func swapRule(_ service: Service, _ shown: TriageItem) throws {
    service.apply([event("pr", 4, ["pr": try JSON(encoding: failingPR(onDepot: false)), "comments": []])], to: "s1")
    let now = try service.shownItem("s1")
    try #require(now.ref == shown.ref)
    try #require(now.options.count > 1)
    try #require(now.options[1].label == shown.options[1].label)
    try #require(now.options[1].action == shown.options[1].action)
    try #require(now.options[1].message == githubMessage)
  }

  /// Chooses the option with the 1-based number as the app does. `message` is left out when it is nil.
  private static func choose(
    _ service: Service, _ shown: TriageItem, _ way: Way, option number: Int = 2, message: JSON?
  ) -> Response {
    let option = shown.options[number - 1]
    var args: [String: JSON] = ["session": "s1", "ref": .string(shown.ref)]
    switch way {
    case .clicked:
      args["option"] = .string(String(number))
      args["label"] = .string(option.label)
      args["action"] = .string(option.action.rawValue)
      args["message"] = message
    case .picked:
      args["options"] = [.string(String(number))]
      args["labels"] = [.string(option.label)]
      args["messages"] = message.map { [$0] }
    }
    return service.handleOnLargeStack(Request(op: "choose", args: .object(args)))
  }

  @Test(arguments: Way.allCases)
  func aChoiceWhoseMessageChangedUnderItsLabelIsRefused(_ way: Way) throws {
    try Self.withCard(way) { service, shown in
      try Self.swapRule(service, shown)

      let response = Self.choose(service, shown, way, message: .string(shown.options[1].message!))

      try expectStale(response, service)
    }
  }

  @Test(arguments: Way.allCases)
  func aChoiceWithTheMessageThatTheOptionStillHasIsSent(_ way: Way) throws {
    try Self.withCard(way) { service, shown in
      let message = try #require(shown.options[1].message)

      let response = Self.choose(service, shown, way, message: .string(message))

      #expect(response.ok, "\(response.error ?? "")")
      #expect(try sentTexts(service) == [message])
    }
  }

  @Test(arguments: Way.allCases)
  func aChoiceOfAnotherOptionThanTheChangedOneIsSent(_ way: Way) throws {
    try Self.withCard(way) { service, shown in
      try Self.swapRule(service, shown)

      let response = Self.choose(service, shown, way, option: 1, message: .string(Self.own))

      #expect(response.ok, "\(response.error ?? "")")
      #expect(try sentTexts(service) == [Self.own])
    }
  }

  @Test(arguments: Way.allCases)
  func anOlderClientThatSendsNoMessageSendsWhatTheOptionHoldsNow(_ way: Way) throws {
    try Self.withCard(way) { service, shown in
      try Self.swapRule(service, shown)

      let response = Self.choose(service, shown, way, message: nil)

      #expect(response.ok, "\(response.error ?? "")")
      #expect(try sentTexts(service) == [Self.githubMessage])
    }
  }

  /// A value that sbd can't compare must not turn the check off.
  @Test(
    arguments: Way.allCases, [Named<JSON>("a number", 5), Named<JSON>("null", .null), Named<JSON>("a list", ["a"])])
  func aMalformedMessageIsRefusedWithItsOwnError(_ way: Way, _ message: Named<JSON>) throws {
    try Self.withCard(way) { service, shown in
      let response = Self.choose(service, shown, way, message: message.value)
      let sent = try sentTexts(service)

      #expect(!response.ok)
      #expect(response.error?.contains("message") == true, "\(response.error ?? "sent")")
      #expect(response.error?.contains("new item since you looked") != true, "\(response.error ?? "sent")")
      #expect(sent == [])
    }
  }

  @Test(arguments: [Named<JSON>("too few", []), Named<JSON>("too many", ["a", "b"]), Named<JSON>("a string", "a")])
  func messagesThatDontMatchTheOptionsOneForOneAreRefused(_ messages: Named<JSON>) throws {
    try Self.withCard(.picked) { service, shown in
      let response = service.handleOnLargeStack(
        Request(
          op: "choose",
          args: ["session": "s1", "ref": .string(shown.ref), "options": ["2"], "messages": messages.value]))
      let sent = try sentTexts(service)

      #expect(!response.ok)
      #expect(response.error?.contains("messages") == true, "\(response.error ?? "sent")")
      #expect(sent == [])
    }
  }
}

/// `send` runs after `choose` has checked the item, and it can first wait for a starting claude or for a host (#1105).
@Suite struct ItemChangedBeforeTheSendTests {
  static let choices: [(CardMessage, String)] = [
    (.ownOption, "Ship it"), (.ruleOption, "Merge main"), (.reviewThreadOption, "Evaluate review comments"),
    (.reviewThreadOption, "Address review comments"),
  ]

  /// Runs `body` with the item and the request that sbd makes from a choice of its option with the label.
  private static func withChosen(
    _ message: CardMessage, _ label: String, _ body: (Service, TriageItem, Request) throws -> Void
  ) throws {
    try AnsweredSummaryCardServiceTests.withCard(message) { service, item in
      let i = try #require(item.options.firstIndex { $0.label == label }, "\(item.options.map(\.label))")
      let args: JSON = [
        "session": "s1", "ref": .string(item.ref), "option": .string(String(i + 1)), "label": .string(label),
      ]
      nonisolated(unsafe) let unsafe = service
      let chosen = try onLargeStack { try unsafe.queue.sync { try unsafe.chooseRequest(args, caller: .inProcess) } }
      try #require(chosen.op == "send")
      try body(service, item, chosen)
    }
  }

  @Test(arguments: choices)
  func aChoiceIsNotQueuedOnceAPromptTakesOverTheItem(_ message: CardMessage, _ label: String) throws {
    try Self.withChosen(message, label) { service, item, chosen in
      service.apply(
        [event("PermissionRequest", 5, ["tool_name": "Bash", "tool_input": ["command": "ls"]])], to: "s1")
      try #require(try service.shownItem("s1").ref != item.ref)

      let response = service.handleOnLargeStack(chosen)

      try expectStale(response, service)
    }
  }

  @Test(arguments: choices)
  func aChoiceOnTheSameItemIsQueued(_ message: CardMessage, _ label: String) throws {
    try Self.withChosen(message, label) { service, _, chosen in
      let response = service.handleOnLargeStack(chosen)
      let sent = try AnsweredSummaryCardServiceTests.sent(service).map { $0.data["text"] }

      #expect(response.ok, "\(response.error ?? "")")
      #expect(sent == [chosen.args["text"]])
    }
  }
}
