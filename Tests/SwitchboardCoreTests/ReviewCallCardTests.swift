import Foundation
import Testing

@testable import SwitchboardCore

/// A review comment on acme/widgets#42 whose id is `id`.
private func commentURL(_ id: Int64) -> String { "https://github.com/acme/widgets/pull/42#discussion_r\(id)" }

private func rawCall(_ thread: JSON, legit: JSON = true, reason: JSON = "It names a real bug.") -> JSON {
  ["thread": thread, "legit": legit, "reason": reason]
}

private func callEntry(_ id: Int64, legit: Bool = true, reason: String = "It names a real bug.") -> JSON {
  rawCall(.string(commentURL(id)), legit: .bool(legit), reason: .string(reason))
}

private func callsCard(_ entries: [JSON]) -> JSON {
  ["summary": "Read each review thread.\nThe calls are on the card.", "reviewCalls": .array(entries)]
}

/// acme/widgets#42, the session's PR in these tests.
private let sessionPR = readyPR()

private func callsCleaned(_ entries: [JSON], pr: PullRequest? = sessionPR) throws -> TriageCard.Cleaned {
  try TriageCard.clean(callsCard(entries), pr: pr)
}

/// The `reviewCalls` that a session writes with `sb summary set`: one legit or not-legit call per review thread.
extension TriageCardTests {
  @Suite struct ReviewCalls {
    @Test func keepsAValidCall() throws {
      let result = try callsCleaned([callEntry(1001, legit: true, reason: "The guard skips nil.")])

      #expect(result.dropped.isEmpty)
      let call = try #require(result.card.reviewCalls.first)
      #expect(result.card.reviewCalls.count == 1)
      #expect(call.id == 1001)
      #expect(call.url == commentURL(1001))
      #expect(call.verdict.legit == true)
      #expect(call.verdict.reason == "The guard skips nil.")
    }

    @Test func keepsANotLegitCall() throws {
      let result = try callsCleaned([callEntry(1001, legit: false, reason: "The value is never nil.")])

      #expect(result.card.reviewCalls.map(\.verdict.legit) == [false])
      #expect(result.dropped.isEmpty)
    }

    /// The id is the one that `ReplyTarget.parse` reads, as `MergeReview.Thread.rootId` is.
    @Test(arguments: [
      "https://github.com/acme/widgets/pull/42#r1001",
      "https://github.com/acme/widgets/pull/42/files#discussion_r1001",
      "https://github.com/acme/widgets/pull/42/changes#discussion_r1001",
      "https://github.com/Acme/Widgets/pull/42#discussion_r1001",
    ])
    func eachReviewCommentURLFormGivesTheCommentsId(_ url: String) throws {
      let result = try callsCleaned([rawCall(.string(url))])

      #expect(result.card.reviewCalls.map(\.id) == [1001])
      #expect(result.card.reviewCalls.map(\.url) == [url])
      #expect(result.dropped.isEmpty)
    }

    @Test(arguments: [
      Named("an issue comment", JSON.string("https://github.com/acme/widgets/pull/42#issuecomment-1001")),
      Named("a review", JSON.string("https://github.com/acme/widgets/pull/42#pullrequestreview-1001")),
      Named("a PR without a fragment", JSON.string("https://github.com/acme/widgets/pull/42")),
      Named("an issue", JSON.string("https://github.com/acme/widgets/issues/42#discussion_r1001")),
      Named("another host", JSON.string("https://example.com/acme/widgets/pull/42#discussion_r1001")),
      Named("http", JSON.string("http://github.com/acme/widgets/pull/42#discussion_r1001")),
      Named("not a URL", JSON.string("not a url")),
      Named("an empty string", JSON.string("")),
      Named("the string null", JSON.string("null")),
      Named("a number", JSON.number(1001)),
      Named("null", JSON.null),
      Named("an object", JSON.object(["url": .string(commentURL(1001))])),
    ])
    func dropsACallWhoseThreadIsNotAReviewComment(_ thread: Named<JSON>) throws {
      let result = try callsCleaned([rawCall(thread.value), callEntry(1002)])

      #expect(result.card.reviewCalls.map(\.id) == [1002])
      #expect(result.dropped.count == 1, "\(result.dropped)")
    }

    @Test func dropsACallWithoutAThread() throws {
      let result = try callsCleaned([["legit": true, "reason": "It names a real bug."], callEntry(1002)])

      #expect(result.card.reviewCalls.map(\.id) == [1002])
      #expect(result.dropped.count == 1)
    }

    @Test(arguments: [
      Named("text", JSON.string("true")),
      Named("a number", JSON.number(1)),
      Named("null", JSON.null),
      Named("an array", JSON.array([.bool(true)])),
    ])
    func dropsACallWhoseLegitIsNotABool(_ legit: Named<JSON>) throws {
      let result = try callsCleaned([rawCall(.string(commentURL(1001)), legit: legit.value), callEntry(1002)])

      #expect(result.card.reviewCalls.map(\.id) == [1002])
      #expect(result.dropped.count == 1, "\(result.dropped)")
    }

    @Test func dropsACallWithoutLegit() throws {
      let result = try callsCleaned([
        ["thread": .string(commentURL(1001)), "reason": "It names a real bug."], callEntry(1002),
      ])

      #expect(result.card.reviewCalls.map(\.id) == [1002])
      #expect(result.dropped.count == 1)
    }

    @Test(arguments: [
      Named("missing", JSON.null), Named("empty", JSON.string("")), Named("blank", JSON.string("  \n ")),
      Named("a number", JSON.number(3)),
    ])
    func dropsACallWithoutAReason(_ reason: Named<JSON>) throws {
      var entry: [String: JSON] = ["thread": .string(commentURL(1001)), "legit": true]
      if reason.value != .null { entry["reason"] = reason.value }

      let result = try callsCleaned([.object(entry), callEntry(1002)])

      #expect(result.card.reviewCalls.map(\.id) == [1002])
      #expect(result.dropped.count == 1, "\(result.dropped)")
    }

    @Test func cutsALongReasonToOneLineOfTheLineLength() throws {
      let long = String(repeating: "x", count: 3_000)

      let call = try #require(try callsCleaned([callEntry(1001, reason: long)]).card.reviewCalls.first)

      #expect(call.verdict.reason.count == TriageCard.lineLength)
    }

    @Test func putsAMultilineReasonOnOneLine() throws {
      let call = try #require(
        try callsCleaned([callEntry(1001, reason: "The guard skips nil.\nIt also skips zero.")]).card.reviewCalls.first)

      #expect(!call.verdict.reason.contains("\n"))
      #expect(call.verdict.reason.contains("The guard skips nil."))
      #expect(call.verdict.reason.contains("It also skips zero."))
    }

    @Test func keepsTheFirstTenCallsAndSaysSo() throws {
      let ids = (1001...1012).map { Int64($0) }

      let result = try callsCleaned(ids.map { callEntry($0) })

      #expect(MergeDetails.maxThreadDetails == 10)
      #expect(result.card.reviewCalls.map(\.id) == Array(ids.prefix(MergeDetails.maxThreadDetails)))
      #expect(
        result.dropped.contains { $0.contains("after the first \(MergeDetails.maxThreadDetails)") }, "\(result.dropped)"
      )
    }

    @Test func keepsTenCallsWithoutDroppingAny() throws {
      let ids = (1001...1010).map { Int64($0) }

      let result = try callsCleaned(ids.map { callEntry($0) })

      #expect(result.card.reviewCalls.map(\.id) == ids)
      #expect(result.dropped.isEmpty)
    }

    @Test func aLaterCallWithTheSameIdReplacesTheEarlierOne() throws {
      let result = try callsCleaned([
        callEntry(1001, legit: true, reason: "First call."), callEntry(1002),
        callEntry(1001, legit: false, reason: "Second call."),
      ])

      let calls = result.card.reviewCalls.filter { $0.id == 1001 }
      #expect(calls.count == 1)
      #expect(calls.first?.verdict.legit == false)
      #expect(calls.first?.verdict.reason == "Second call.")
      #expect(Set(result.card.reviewCalls.map(\.id)) == [1001, 1002])
    }

    /// Two URL forms of one comment give one id, so the later call still replaces the earlier one.
    @Test func aLaterCallInAnotherURLFormOfTheSameCommentReplacesTheEarlierOne() throws {
      let result = try callsCleaned([
        callEntry(1001, legit: true, reason: "First call."),
        rawCall(
          .string("https://github.com/acme/widgets/pull/42/files#r1001"), legit: false, reason: "Second call."),
      ])

      #expect(result.card.reviewCalls.count == 1)
      #expect(result.card.reviewCalls.first?.verdict.reason == "Second call.")
      #expect(result.card.reviewCalls.first?.url == "https://github.com/acme/widgets/pull/42/files#r1001")
    }

    @Test func aCardWithoutReviewCallsHasNone() throws {
      #expect(try TriageCard.clean(["summary": "Did the work."]).card.reviewCalls.isEmpty)
    }

    @Test(arguments: [JSON.string("calls"), .number(3), .object(["thread": .string(commentURL(1001))])])
    func reviewCallsThatAreNotAListGiveNone(_ calls: JSON) throws {
      let result = try TriageCard.clean(["summary": "Did the work.", "reviewCalls": calls])

      #expect(result.card.reviewCalls.isEmpty)
      #expect(result.dropped == ["review calls: it is not a list"])
    }

    /// Event JSON stores a number as a Double. An id of 2^53 or above could come back as another number, or fail to
    /// decode and lose the whole card. 2^53 + 1 reads back as 2^53, so 2^53 is refused too. 2^53 + 2 survives the
    /// Double exactly, so the check must compare the number and not test a round trip.
    @Test(arguments: [Int64.max, 1 << 53, (1 << 53) + 1, (1 << 53) + 2])
    func dropsACallWhoseIdIsNotBelow2To53(_ id: Int64) throws {
      let result = try callsCleaned([callEntry(id), callEntry(1002)])

      #expect(result.card.reviewCalls.map(\.id) == [1002])
      #expect(result.dropped.count == 1, "\(result.dropped)")
      #expect(result.dropped.first?.contains(String(id)) == true, "\(result.dropped)")
    }

    @Test func keepsACallWhoseIdIsJustBelow2To53AndItSurvivesTheEventJSON() throws {
      let id: Int64 = (1 << 53) - 1
      #expect(JSON.idLimit == 1 << 53)
      var summary = sessionCard
      summary.reviewCalls = try callsCleaned([callEntry(id)]).card.reviewCalls
      try #require(summary.reviewCalls.map(\.id) == [id])

      let decoded = try JSONCoding.convert(try JSON(encoding: summary), to: TriageSummary.self)

      #expect(decoded.reviewCalls.map(\.id) == [id])
    }

    /// The same comment id on another PR is another comment. It drops before the calls on the session's PR replace
    /// each other, so it can't replace the call on the session's PR.
    @Test(arguments: [
      "https://github.com/acme/widgets/pull/43#discussion_r101",
      "https://github.com/acme/gadgets/pull/42#discussion_r101",
    ])
    func aLaterCallWithTheSameIdOnAnotherPRDropsAndKeepsTheFirst(_ url: String) throws {
      let result = try callsCleaned([callEntry(101, reason: "On 42."), rawCall(.string(url), reason: "Elsewhere.")])

      #expect(result.card.reviewCalls.map(\.verdict.reason) == ["On 42."])
      #expect(result.card.reviewCalls.map(\.target.pr) == [42])
      #expect(result.dropped == ["review call \"\(url)\": it is not on the session's PR"])
    }

    /// The wrong-PR entry drops before the cap, so it takes none of the 10 places.
    @Test func aCallOnAnotherPRBeforeTenValidCallsLeavesAllTen() throws {
      let wrong = "https://github.com/acme/widgets/pull/43#discussion_r1"
      let result = try callsCleaned([rawCall(.string(wrong))] + (1...10).map { callEntry(Int64($0)) })

      #expect(result.card.reviewCalls.map(\.id) == (1...10).map { Int64($0) })
      #expect(result.dropped == ["review call \"\(wrong)\": it is not on the session's PR"])
    }

    @Test func theEleventhValidCallStillDrops() throws {
      let result = try callsCleaned((1...11).map { callEntry(Int64($0)) })

      #expect(result.card.reviewCalls.map(\.id) == (1...10).map { Int64($0) })
      #expect(result.dropped == ["review calls after the first 10"])
    }

    @Test func withoutAPREveryCallDropsAndSaysSo() throws {
      let result = try callsCleaned([callEntry(101), callEntry(102)], pr: nil)

      #expect(result.card.reviewCalls.isEmpty)
      #expect(result.dropped == [Int64(101), 102].map { "review call \"\(commentURL($0))\": the session has no PR" })
    }

    /// GitHub ignores a repo's case, so both URLs name one comment.
    @Test func aLaterCallOnTheSamePRInAnotherCaseReplacesTheEarlierOne() throws {
      let result = try callsCleaned([
        callEntry(101, reason: "First call."),
        rawCall(.string("https://github.com/Acme/Widgets/pull/42#discussion_r101"), reason: "Second call."),
      ])

      #expect(result.card.reviewCalls.map(\.verdict.reason) == ["Second call."])
    }
  }
}

/// Why `sb summary set` drops a call for the session's PR.
extension TriageCardTests {
  @Suite struct ReviewCallDropReason {
    private func call(_ url: String) throws -> ReviewCall {
      try ReviewCall.parse(rawCall(.string(url)))
    }

    private var pr: PullRequest {
      var pr = readyPR()
      pr.repo = "acme/widgets"
      pr.number = 42
      return pr
    }

    @Test func aCallOnTheSessionsPRIsKept() throws {
      #expect(ReviewCall.dropReason(try call(commentURL(101)), pr: pr) == nil)
    }

    /// A host that sets a session's card may not see the repository of the session's PR, so the reason names no PR.
    @Test(arguments: [
      "https://github.com/acme/widgets/pull/43#discussion_r101",
      "https://github.com/acme/gadgets/pull/42#discussion_r101",
    ])
    func aCallOnAnotherPRSaysSoWithoutNamingTheSessionsPR(_ url: String) throws {
      let reason = ReviewCall.dropReason(try call(url), pr: pr)

      #expect(reason == "it is not on the session's PR")
    }

    @Test func aSessionWithoutAPRDropsEveryCall() throws {
      #expect(ReviewCall.dropReason(try call(commentURL(101)), pr: nil) == "the session has no PR")
    }

    /// A merge request has no GitHub review threads, even one whose project path and number match the call's.
    @Test func aGitLabMergeRequestDropsACallWithTheSamePathAndNumber() throws {
      var mr = pr
      mr.id = "https://gitlab.com/acme/widgets/-/merge_requests/42"
      mr.url = mr.id
      try #require(mr.gitlabHost != nil)

      let reason = ReviewCall.dropReason(try call(commentURL(101)), pr: mr)

      #expect(reason == "the session's PR is a GitLab merge request, which has no GitHub review threads")
    }
  }
}

/// A card field that holds a list, given as another JSON value.
extension TriageCardTests {
  @Suite struct ListFields {
    static let fields: [(key: String, name: String)] = [
      ("options", "options"), ("callouts", "callouts"), ("decisions", "decisions"), ("drafts", "drafts"),
      ("reviewCalls", "review calls"),
    ]
    static let values: [JSON] = [.object(["label": "Go"]), .string("Go"), .number(1), .bool(true)]

    @Test(arguments: fields.map(\.key), values)
    func aFieldThatIsNotAListSaysSo(_ key: String, _ value: JSON) throws {
      let name = try #require(Self.fields.first { $0.key == key }?.name)

      let result = try TriageCard.clean(["summary": "Did the work.", key: value])

      #expect(result.dropped == ["\(name): it is not a list"])
    }

    @Test(arguments: fields.map(\.key))
    func aNullFieldDropsNothing(_ key: String) throws {
      let result = try TriageCard.clean(["summary": "Did the work.", key: .null])

      #expect(result.dropped.isEmpty, "\(result.dropped)")
    }
  }
}

extension TriageCardTests {
  @Suite struct ReviewCallsCoding {
    @Test func aSummaryWithCallsRoundTrips() throws {
      var summary = sessionCard
      summary.reviewCalls = try callsCleaned([callEntry(1001), callEntry(1002, legit: false)]).card.reviewCalls
      try #require(summary.reviewCalls.count == 2)

      let decoded = try JSONCoding.convert(try JSON(encoding: summary), to: TriageSummary.self)

      #expect(decoded == summary)
      #expect(decoded.reviewCalls == summary.reviewCalls)
    }

    @Test func aSummaryWithCallsEncodesThem() throws {
      var summary = sessionCard
      summary.reviewCalls = try callsCleaned([callEntry(1001, reason: "The guard skips nil.")]).card.reviewCalls

      let call = try #require(try JSON(encoding: summary)["reviewCalls"]?.array?.first)

      #expect(call["target"]?["repo"]?.string == "acme/widgets")
      #expect(call["target"]?["pr"]?.int == 42)
      #expect(call["target"]?["id"]?.int == 1001)
      #expect(call["url"]?.string == commentURL(1001))
      #expect(call["verdict"]?["legit"]?.bool == true)
      #expect(call["verdict"]?["reason"]?.string == "The guard skips nil.")
    }

    /// A `summary` event that an older sbd recorded has no `reviewCalls`.
    @Test func aSummaryFromAnOlderSbdDecodesWithoutCalls() throws {
      let old: JSON = ["title": "t", "kind": "review", "summary": "s"]

      #expect(try JSONCoding.convert(old, to: TriageSummary.self).reviewCalls.isEmpty)
    }
  }
}

/// A session drafts a reply for every thread that the flow covers, up to the threads that the panel shows.
extension TriageCardTests {
  @Suite struct ReviewDraftCap {
    private func draftsCard(_ count: Int) -> JSON {
      [
        "summary": "Drafted the replies.\nPost them.",
        "drafts": .array(
          (1...count).map { n in
            [
              "label": .string("Reply \(n)"), "text": .string("Reply \(n)."),
              "replyTo": .string(commentURL(Int64(1000 + n))),
            ]
          }),
      ]
    }

    @Test func theDraftCapIsTheShownThreadCap() {
      #expect(TriageDrafts.maxDrafts == MergeDetails.maxThreadDetails)
      #expect(TriageDrafts.maxDrafts == 10)
    }

    @Test func tenDraftsAllKeep() throws {
      let result = try TriageCard.clean(draftsCard(10))

      #expect(result.card.drafts.count == 10)
      #expect(result.dropped.isEmpty)
    }

    @Test func theEleventhDraftDrops() throws {
      let result = try TriageCard.clean(draftsCard(11))

      #expect(result.card.drafts.map(\.text) == (1...10).map { "Reply \($0)." })
      #expect(result.dropped.count == 1, "\(result.dropped)")
    }

    /// The summarizer's schema keeps its own cap. A change to `TriageDrafts.maxDrafts` does not change how many
    /// drafts the model may return.
    @Test func theSummarizersSchemaStillAllowsFiveDrafts() {
      #expect(TriageSummarizer.schema["properties"]?["drafts"]?["maxItems"] == 5)
    }
  }
}

/// The two actions only send the session a message that sbd builds, so a session's card can't name them.
extension TriageCardTests {
  @Suite struct ReviewThreadActions {
    @Test func theWritableActionsStayTheSix() {
      #expect(Set(TriageAction.writable) == [.send, .reply, .merge, .wait, .pause, .done])
    }

    @Test(arguments: [TriageAction.evaluateThreads, .addressThreads])
    func neitherActionIsWritable(_ action: TriageAction) {
      #expect(!TriageAction.writable.contains(action))
    }

    @Test(arguments: [TriageAction.evaluateThreads, .addressThreads])
    func aCardThatNamesEitherActionDropsTheOption(_ action: TriageAction) throws {
      let raw = card(options: [
        ["label": "Address them", "action": .string(action.rawValue)], ["label": "Fine", "action": "send"],
      ])

      let result = try cleaned(raw)

      #expect(result.card.options.map(\.label) == ["Fine"])
      #expect(result.dropped.count == 1)
    }

    /// `sb choose` names an option by its label, trimmed and without regard to case. A card's option with a review
    /// thread option's label would run its own action, such as a merge, once the review thread option is absent.
    @Test(
      arguments: [
        "Address review comments", "Evaluate review comments", "address REVIEW comments", "  Address review comments  ",
      ], ["merge", "send", "done"])
    func aCardOptionWithAReviewThreadOptionsLabelDrops(_ label: String, _ action: String) throws {
      try #require(TriageAction.writable.map(\.rawValue).contains(action))
      let raw = card(options: [
        ["label": .string(label), "action": .string(action)], ["label": "Fine", "action": "send"],
      ])

      let result = try cleaned(raw)

      #expect(result.card.options.map(\.label) == ["Fine"])
      let trimmed = label.trimmingCharacters(in: .whitespaces)
      #expect(
        result.dropped == [
          "option \"\(oneLine(label, max: 40))\": \"\(trimmed)\" is the label of an option that Switchboard adds to review threads"
        ])
    }

    @Test func aLabelThatOnlyContainsAReviewThreadOptionsLabelStays() throws {
      let raw = card(options: [["label": "Address review comments later", "action": "send"], ["label": "Fine"]])

      #expect(try cleaned(raw).card.options.map(\.label) == ["Address review comments later", "Fine"])
    }

    @Test(arguments: Triage.reviewThreadOptions.map(\.label))
    func aDecisionWithAReviewThreadOptionsLabelDrops(_ label: String) throws {
      let options: [JSON] = [["label": .string(label.uppercased())], ["label": "Skip"]]
      let others: [JSON] = [2, 3].map { n in
        [
          "number": .number(Double(n)), "header": "Other", "question": "Which?",
          "options": [["label": "A"], ["label": "B"]],
        ]
      }
      let raw: JSON = [
        "summary": "Three choices.",
        "decisions": .array(
          [["number": 1, "header": "Threads", "question": "Which?", "options": .array(options)]] + others),
      ]

      let result = try cleaned(raw)

      #expect(result.card.decisions.map(\.number) == [2, 3])
      #expect(result.dropped.count == 1, "\(result.dropped)")
      #expect(
        result.dropped.first?.contains("the label of an option that Switchboard adds") == true, "\(result.dropped)")
    }

    /// A lone decision's options become the card's options, so its label check guards the card's options too.
    @Test func aLoneDecisionWithAReviewThreadOptionsLabelAddsNoOption() throws {
      let raw: JSON = [
        "summary": "One choice.",
        "decisions": [
          [
            "number": 1, "header": "Threads", "question": "Which?",
            "options": [["label": "Address review comments"], ["label": "Skip"]],
          ]
        ],
      ]

      let result = try cleaned(raw)

      #expect(result.card.options.isEmpty)
      #expect(result.card.decisions.isEmpty)
    }

    @Test(arguments: [TriageAction.evaluateThreads, .addressThreads])
    func neitherActionWaitsOnGh(_ action: TriageAction) {
      #expect(!action.isSlow)
    }

    @Test(arguments: [TriageAction.evaluateThreads, .addressThreads])
    func neitherActionNeedsAClick(_ action: TriageAction) {
      #expect(!action.needsClick)
    }

    @Test(arguments: [TriageAction.evaluateThreads, .addressThreads])
    func neitherActionIsAMerge(_ action: TriageAction) {
      #expect(!action.isMerge)
    }
  }
}

/// `sb summary help` prints these instructions.
extension TriageCardTests {
  @Suite struct ReviewCallInstructions {
    @Test func theInstructionsDocumentReviewCalls() {
      let text = TriageCard.instructions

      #expect(text.contains("reviewCalls"))
      #expect(text.contains("legit"))
      #expect(text.contains("reason"))
      #expect(text.contains("thread"))
    }

    @Test func theInstructionsQuoteTheNewDraftCap() {
      #expect(TriageCard.instructions.contains("up to \(TriageDrafts.maxDrafts)"))
    }
  }
}
