import Foundation
import Testing

@testable import SwitchboardCore

/// A ready PR #42 that alice approved on its head.
private func greenReadyPR() -> PullRequest {
  readyPR(reviewDecision: .approved, verdicts: [sampleVerdict("alice", "APPROVED", on: samplePRHead)])
}

/// An acknowledgment of the Ready to merge verdict with `reason`.
private func ackEvent(_ t: Int64, _ reason: String, head: String) throws -> Event {
  let data = try JSON(encoding: Acknowledgment(state: .readyToMerge, reason: reason, head: head))
  return event("ack", t, data.object ?? [:])
}

private let trunkBotComment = PRComment(
  id: "IC_trunk", author: TrunkComments.author, createdAt: "2026-10-25T00:00:00Z", body: "<!-- Trunk Merge -->")

private let now: Int64 = 10

private func verdict(_ facts: SessionFacts, _ s: Session = session()) -> Verdict {
  Attention.shown(
    Attention.evaluate(s, facts, now: now), facts, now: now, acknowledgedMs: RecheckSettings().acknowledgedMs)
}

/// The suites nest under one name, so `--filter MergeAttentionTests` runs them all.
@Suite struct MergeAttentionTests {}

extension MergeAttentionTests {
  @Suite struct ReadyToMergeState {
    @Test func readyToMergeComesRightAfterNeedsYou() {
      let all = AttentionState.allCases

      #expect(all.firstIndex(of: .readyToMerge) == all.firstIndex(of: .needsYou)! + 1)
    }

    @Test func readyToMergeIsTitledReadyToMerge() {
      #expect(AttentionState.readyToMerge.title == "Ready to merge")
    }

    @Test func readyToMergeEncodesAsSnakeCase() {
      #expect(AttentionState.readyToMerge.rawValue == "ready_to_merge")
    }
  }
}

extension MergeAttentionTests {
  @Suite struct MergeFacts {
    @Test func mergeEventSetsTheMergeAttempt() {
      let f = facts([mergeEvent(1, head: "abc", "failed", error: "not mergeable")])

      #expect(f.merge == MergeAttempt(head: "abc", result: .failed, error: "not mergeable"))
    }

    @Test func laterMergeEventReplacesTheEarlierOne() {
      let f = facts([mergeEvent(1, head: "abc", "failed", error: "boom"), mergeEvent(2, head: "abc", "merged")])

      #expect(f.merge == MergeAttempt(head: "abc", result: .merged))
    }

    /// An event that sbd recorded before Acknowledge can hold `dismissed`, which MergeAttempt does not decode.
    @Test func dismissedMergeEventNoLongerDecodes() {
      let f = facts([mergeEvent(1, head: "abc", "dismissed")])

      #expect(f.merge == nil)
    }
  }
}

extension MergeAttentionTests {
  @Suite struct MergeAttention {
    @Test func readyPRIsReadyToMerge() throws {
      let f = try prFacts(readyPR())

      #expect(verdict(f) == Verdict(state: .readyToMerge, reason: "#42 is ready to merge"))
    }

    @Test func prWhoseDefaultBranchDidNotLoadIsReadyToMerge() throws {
      let f = try prFacts(readyPR(defaultBranch: nil))

      #expect(verdict(f).state == .readyToMerge)
    }

    @Test(arguments: [
      ([sampleVerdict("alice", "APPROVED")], "#42 is ready to merge, approved by alice"),
      (
        [sampleVerdict("bob", "APPROVED"), sampleVerdict("alice", "APPROVED")],
        "#42 is ready to merge, approved by alice and bob"
      ),
    ])
    func approvedReadyPRNamesItsApprovers(_ verdicts: [Review], _ reason: String) throws {
      let f = try prFacts(readyPR(reviewDecision: .approved, verdicts: verdicts))

      #expect(verdict(f) == Verdict(state: .readyToMerge, reason: reason))
    }

    @Test func readyPRWithoutAReviewDecisionButWithAnApprovalNamesTheApprover() throws {
      let f = try prFacts(readyPR(reviewDecision: nil, verdicts: [sampleVerdict("alice", "APPROVED")]))

      #expect(verdict(f) == Verdict(state: .readyToMerge, reason: "#42 is ready to merge, approved by alice"))
    }

    @Test(arguments: [
      ("draft", readyPR(draft: true)),
      ("conflicting", readyPR(mergeable: .conflicting)),
      ("mergeability unknown", readyPR(mergeable: .unknown)),
      ("mergeability not read", readyPR(mergeable: nil)),
      ("checks failed", readyPR(checks: "FAILURE")),
      ("checks errored", readyPR(checks: "ERROR")),
      ("checks pending", readyPR(checks: "PENDING")),
      ("checks expected", readyPR(checks: "EXPECTED")),
      ("no checks", readyPR(checks: nil)),
      ("review required", readyPR(reviewDecision: .reviewRequired)),
      ("changes requested", readyPR(reviewDecision: .changesRequested)),
      (
        "changes requested on the head without a decision",
        readyPR(verdicts: [sampleVerdict("alice", "CHANGES_REQUESTED", on: samplePRHead)])
      ),
      (
        "changes requested on an older commit without a decision",
        readyPR(verdicts: [sampleVerdict("alice", "CHANGES_REQUESTED", on: "older")])
      ),
      ("merged base", readyPR(base: "haacked/parent", mergedBase: 41)),
      ("stacked on another branch", readyPR(base: "haacked/parent")),
      ("review requested", readyPR(reviewRequests: ["alice"])),
    ])
    func prThatCannotMergeIsNotReadyToMerge(_ label: String, _ pr: PullRequest) throws {
      let f = try prFacts(pr)

      #expect(verdict(f).state != .readyToMerge, "\(label)")
    }

    @Test(arguments: [
      TrunkQueueState.submitted, .pending, .testing, .passed, .failing, .queued, .merged, .removed, .unknown,
    ])
    func prWithATrunkQueueStateIsNotReadyToMerge(_ queue: TrunkQueueState) throws {
      let f = try prFacts(
        readyPR(reviewDecision: .approved, verdicts: [sampleVerdict("alice", "APPROVED")], queue: queue))

      #expect(verdict(f).state != .readyToMerge)
    }

    @Test func prWithATrunkCommentAmongOtherCommentsOffersEnqueue() throws {
      let comments = [
        PRComment(id: "IC_gh", author: "github-actions[bot]", createdAt: "2026-10-24T00:00:00Z"), trunkBotComment,
      ]
      let f = try prFacts(withDetails(greenReadyPR(), MergeDetails()), comments: comments)

      #expect(verdict(f) == Verdict(state: .readyToMerge, reason: "#42 is ready to merge, approved by alice"))
      #expect(verdict(f).options.map(\.label) == ["Enqueue #42", "Acknowledge"])
    }

    /// A busy PR in a Trunk repository: Trunk's comment is outside the
    /// comments the poller reads, so only the repository's `.trunk` folder
    /// shows the queue.
    @Test func prInARepositoryWithATrunkFolderOffersEnqueue() throws {
      let comments = (0..<25).map {
        PRComment(id: "IC_\($0)", author: "github-actions[bot]", createdAt: "2026-10-24T00:00:\(10 + $0)Z")
      }
      var pr = withDetails(greenReadyPR(), MergeDetails())
      pr.trunkConfig = true
      let f = try prFacts(pr, comments: comments)

      #expect(verdict(f) == Verdict(state: .readyToMerge, reason: "#42 is ready to merge, approved by alice"))
      #expect(verdict(f).options.map(\.label) == ["Enqueue #42", "Acknowledge"])
    }

    @Test(arguments: [(Bool?.none, Bool?.some(false)), (false, nil), (nil, nil)])
    func prWhoseMergeMethodWasNotReadHasNoMergeOption(_ trunkConfig: Bool?, _ mergeQueue: Bool?) throws {
      let f = try prFacts(readyPR(trunkConfig: trunkConfig, mergeQueue: mergeQueue))

      #expect(
        verdict(f)
          == Verdict(
            state: .readyToMerge,
            reason: "#42 is ready to merge; can't tell how acme/widgets merges, so merge it on GitHub"))
      #expect(verdict(f).options.map(\.action) == [.dismiss])
    }

    @Test func prWithOnlyOtherBotCommentsIsReadyToMerge() throws {
      let comments = [PRComment(id: "IC_gh", author: "github-actions[bot]", createdAt: "2026-10-24T00:00:00Z")]
      let f = try prFacts(readyPR(), comments: comments)

      #expect(verdict(f).state == .readyToMerge)
    }

    @Test(arguments: [PRState.merged, .closed])
    func finishedPRIsNotReadyToMerge(_ state: PRState) throws {
      var pr = readyPR()
      pr.state = state
      let f = try prFacts(pr, dirty: 0)

      #expect(verdict(f).state != .readyToMerge)
    }

    @Test(arguments: [
      Dependency(via: .body, repo: "acme/widgets", number: 7, state: .open),
      Dependency(via: .body, repo: "acme/widgets", number: 7, state: nil),
      Dependency(via: .stack, repo: "acme/widgets", number: 7, state: .open),
      Dependency(via: .body, repo: "acme/widgets", number: 7, deploy: true, state: .merged, deployed: false),
    ])
    func prThatADependencyHoldsIsNotReadyToMerge(_ dependency: Dependency) throws {
      let f = try prFacts(readyPR(), then: [try dependenciesEvent(3, [dependency])])

      #expect(verdict(f).state != .readyToMerge)
    }

    @Test func prWhoseDependenciesResolvedIsReadyToMerge() throws {
      let resolved = Dependency(via: .body, repo: "acme/widgets", number: 7, state: .merged)
      let f = try prFacts(readyPR(), then: [try dependenciesEvent(3, [resolved])])

      #expect(verdict(f).state == .readyToMerge)
    }

    // An idle session only

    @Test func readyPRWhileATurnRunsIsWorking() throws {
      let f = try prFacts(readyPR(), then: [event("UserPromptSubmit", 4, ["prompt": "keep going"])])

      #expect(verdict(f).state == .working)
    }

    @Test func readyPRWithAnOpenPermissionNeedsYou() throws {
      let f = try prFacts(
        readyPR(),
        then: [
          event("UserPromptSubmit", 4, ["prompt": "keep going"]),
          event("PermissionRequest", 5, tool("Bash", ["command": "rm -rf build"])),
        ])

      #expect(verdict(f) == Verdict(state: .needsYou, reason: "approve `rm -rf build`"))
    }

    @Test func readyPRWithAnOpenQuestionNeedsYou() throws {
      let input: [String: JSON] = ["questions": [["question": "Which fruit?"]]]
      let f = try prFacts(
        readyPR(),
        then: [
          event("UserPromptSubmit", 4, ["prompt": "keep going"]),
          event("PreToolUse", 5, tool("AskUserQuestion", input, id: "q")),
        ])

      #expect(verdict(f) == Verdict(state: .needsYou, reason: "answer: Which fruit?"))
    }

    @Test func readyPRWithAnOpenWaitIsReadyForReview() throws {
      let f = try prFacts(readyPR(reviewDecision: .reviewRequired))

      #expect(
        verdict(f, session(wait: "the deploy of #42"))
          == sampleReadyForReview("the deploy of #42", checks: "checks success"))
    }

    @Test func readyPRStaysReadyToMergeAfterTheStaleInterval() throws {
      let f = try prFacts(readyPR())

      #expect(Attention.evaluate(session(), f, now: Attention.staleAfterMs + 10).state == .readyToMerge)
    }

    // Conflict reason

    @Test(arguments: [
      ("main", "merge main in; #42 conflicts with main"), ("develop", "merge develop in; #42 conflicts with develop"),
    ])
    func conflictReasonNamesTheBaseBranch(_ base: String, _ reason: String) throws {
      let f = try prFacts(readyPR(base: base, mergeable: .conflicting))

      #expect(verdict(f) == Verdict(state: .needsYou, reason: reason))
    }

    // Merge attempts

    @Test func oldDismissedEventAtTheHeadLeavesThePRReadyToMerge() throws {
      let f = try prFacts(readyPR(), then: [mergeEvent(3, head: samplePRHead, "dismissed")])

      #expect(verdict(f) == Verdict(state: .readyToMerge, reason: "#42 is ready to merge"))
    }

    // Acknowledgments

    @Test func acknowledgedApprovedPRIsWaitingWithItsReason() throws {
      let reason = "#42 is ready to merge, approved by alice"
      let f = try prFacts(
        readyPR(reviewDecision: .approved, verdicts: [sampleVerdict("alice", "APPROVED")]),
        then: [try ackEvent(3, reason, head: samplePRHead)])

      let v = verdict(f)

      #expect(v == Verdict(state: .waiting, reason: reason))
      #expect(v.acknowledged)
    }

    @Test func pushAfterAnAcknowledgmentMakesThePRReadyAgain() throws {
      let f = try prFacts(
        readyPR(),
        then: [
          try ackEvent(3, "#42 is ready to merge", head: samplePRHead),
          event("pr", 4, ["pr": try JSON(encoding: readyPR(headSha: "pushed"))]),
        ])

      let v = verdict(f)

      #expect(v.state == .readyToMerge)
      #expect(!v.acknowledged)
    }

    @Test func acknowledgmentStaysAcrossPollsOfTheSameHead() throws {
      var retitled = readyPR()
      retitled.title = "a new title"
      let f = try prFacts(
        readyPR(),
        then: [
          try ackEvent(3, "#42 is ready to merge", head: samplePRHead),
          event("pr", 4, ["pr": try JSON(encoding: retitled)]),
        ])

      #expect(verdict(f).acknowledged)
    }

    @Test func newTurnAfterAnAcknowledgmentMakesThePRReadyAgain() throws {
      let f = try prFacts(
        readyPR(),
        then: [
          try ackEvent(3, "#42 is ready to merge", head: samplePRHead),
          event("UserPromptSubmit", 4, ["prompt": "one more thing"]),
          event("Stop", 5, ["last_assistant_message": "Pushed."]),
        ])

      let v = verdict(f)

      #expect(v.state == .readyToMerge)
      #expect(!v.acknowledged)
    }

    @Test func failedAttemptAtTheHeadStaysReadyToMerge() throws {
      let f = try prFacts(
        readyPR(), then: [mergeEvent(3, head: samplePRHead, "failed", error: "Pull request is not mergeable")])

      #expect(verdict(f) == Verdict(state: .readyToMerge, reason: "#42 is ready to merge"))
    }

    @Test func mergedAttemptAtTheHeadIsNotReadyToMerge() throws {
      let f = try prFacts(readyPR(), then: [mergeEvent(3, head: samplePRHead, "merged")])

      #expect(verdict(f) == Verdict(state: .waiting, reason: "#42 merged; GitHub has not reported it yet"))
    }

    @Test func mergedAttemptAtAnOlderHeadIsReadyToMerge() throws {
      let f = try prFacts(readyPR(), then: [mergeEvent(3, head: "older", "merged")])

      #expect(verdict(f).state == .readyToMerge)
    }
  }
}

// MARK: - Merge summary

private let gist = "It lets a sibling decide the result in either order."
private let briefText = "It makes cohorts with unknown groups match the same way in any order."
private let approvedFacts = "4 files, +315 -208. Approved by stamphog. Checks passed."

private func approvedPR(
  base: String = "main", mergeable: Mergeable? = .mergeable, checks: String? = "SUCCESS", headSha: String = samplePRHead
) -> PullRequest {
  readyPR(
    headSha: headSha, base: base, mergeable: mergeable, reviewDecision: .approved,
    verdicts: [sampleVerdict("stamphog", "APPROVED", on: headSha)], checks: checks)
}

/// Details that `GitHub.parseMergeDetails` could give for #42.
private func mergeDetails(
  threads: Int = 0, threadsRead: Int? = nil, openThreads: Int = 0, gist: String? = gist, testGaps: [String] = []
) -> MergeDetails {
  MergeDetails(
    additions: 315, deletions: 208, changedFiles: 4, threads: threads, threadsRead: threadsRead ?? threads,
    openThreads: openThreads, description: "The description.", gist: gist, testGaps: testGaps)
}

private func briefEvent(
  _ t: Int64, pr: Int = 42, head: String = samplePRHead, text: String? = nil, goal: String? = nil,
  error: String? = nil, skipped: String? = nil
) -> Event {
  var fields: [String: JSON] = ["pr": .number(Double(pr)), "head": .string(head)]
  if let text { fields["text"] = .string(text) }
  if let goal { fields["goal"] = .string(goal) }
  if let error { fields["error"] = .string(error) }
  if let skipped { fields["skipped"] = .string(skipped) }
  return event(PRBrief.event, t, fields)
}

/// A ready, approved PR #42 with `details` and then `then`.
private func summaryFacts(
  _ pr: PullRequest = approvedPR(), details: MergeDetails? = mergeDetails(), then: [Event] = []
) throws -> SessionFacts {
  try prFacts(withDetails(pr, details), then: then)
}

/// `text` without the backslashes and word joiners that `MarkdownText.escaped` adds.
private func unescaped(_ text: String) -> String {
  var out = ""
  var escaping = false
  for c in text where c != "\u{2060}" {
    if !escaping, c == "\\" {
      escaping = true
      continue
    }
    escaping = false
    out.append(c)
  }
  return out
}

/// The verdict's Summary as the card shows it.
private func shownSummary(_ v: Verdict) -> String? { v.summary.map(unescaped) }

/// A ready PR whose author is haacked, with a code owner requirement and the
/// code owner requests that GitHub made.
private func ownedPR(_ groups: [[String]]?, requests: [String]?, verdicts: [Review] = []) -> PullRequest {
  var pr = readyPR(verdicts: verdicts)
  pr.author = "haacked"
  pr.codeOwners = groups.map { CodeOwnerRequirement(groups: $0) }
  pr.codeOwnerRequests = requests
  return pr
}

private func textHasLinkOrImage(_ text: MarkdownText) -> Bool {
  text.runs.contains { $0.link != nil || $0.image != nil }
}

/// Whether any block, at any depth, holds a link or an image.
private func blockHasLinkOrImage(_ block: MarkdownBlock) -> Bool {
  switch block {
  case .heading(_, let text), .paragraph(let text): textHasLinkOrImage(text)
  case .images: true
  case .list(_, let items): items.contains { $0.blocks.contains(where: blockHasLinkOrImage) }
  case .code, .rule: false
  case .quote(let blocks, _, _): blocks.contains(where: blockHasLinkOrImage)
  case .table(let header, _, let rows): (header + rows.flatMap { $0 }).contains(where: textHasLinkOrImage)
  case .details(let summary, _, let blocks):
    textHasLinkOrImage(summary) || blocks.contains(where: blockHasLinkOrImage)
  case .footnotes(let notes): notes.contains { $0.blocks.contains(where: blockHasLinkOrImage) }
  }
}

private func rendersALinkOrImage(_ markdown: String) -> Bool {
  MarkdownBlock.parse(markdown).contains(where: blockHasLinkOrImage)
}

/// The text of `markdown` when it parses to one paragraph, and nil otherwise.
private func paragraphText(_ markdown: String) -> String? {
  let blocks = MarkdownBlock.parse(markdown)
  guard blocks.count == 1, case .paragraph(let text) = blocks[0] else { return nil }
  return text.plain
}

/// Text that a PR's author or the model controls and that would render as a
/// link or an image if it reached the card as Markdown.
private let hostileText = [
  "[x](file:///etc/passwd)",
  "[x](javascript:alert(1))",
  "<https://evil.example>",
  "<file:///etc/passwd>",
  "![i](https://x.example/y.png)",
  // What `.plain` makes of the escaped `\[x\](y)`.
  "[x](y)",
  "\\[x\\](file:///etc/passwd)",
  "<a href=\"file:///etc/passwd\">x</a>",
  "<img src=\"https://x.example/y.png\">",
  "[x][ref] [ref]: file:///etc/passwd",
  "[x][ref]\n\n[ref]: file:///etc/passwd",
  // GitHub's autolink extension links these without any syntax.
  "see https://evil.example/x now",
  "see www.evil.example now",
  "mail a@evil.example now",
  // U+0600 is a prepend mark and U+0301 a combining mark. Each forms one grapheme cluster with the bracket beside it.
  "\u{0600}[x\u{0600}](file:///etc/passwd)",
  "[\u{0301}x\u{0600}](y:z)",
  "\u{0600}!\u{0600}[i\u{0600}](https://x.example/y.png)",
  "\u{0600}\\[x\u{0600}\\](file:///etc/passwd)",
]

/// Where PR-derived text enters the card.
enum HostilePath: String, CaseIterable, CustomStringConvertible, Sendable {
  case gist, testGap, brief
  var description: String { rawValue }
}

extension MergeAttentionTests {
  @Suite struct MergeSummaryFacts {
    @Test func prEventCarriesTheDetails() throws {
      let f = try summaryFacts()

      #expect(f.pr?.mergeDetails == mergeDetails())
    }

    @Test func laterPREventReplacesTheDetails() throws {
      let f = try summaryFacts(then: [try prEvent(4, withDetails(approvedPR(), mergeDetails(openThreads: 1)))])

      #expect(f.pr?.mergeDetails == mergeDetails(openThreads: 1))
    }

    @Test func prWithoutDetailsHasNoDetails() throws {
      #expect(try summaryFacts(details: nil).pr?.mergeDetails == nil)
    }

    @Test func mergeBriefEventWithTextSetsTheBrief() throws {
      let f = try summaryFacts(then: [briefEvent(4, text: briefText)])

      #expect(f.mergeBrief?.value == PRBrief(pr: 42, head: samplePRHead, text: briefText))
    }

    @Test func mergeBriefErrorKeepsTheLastBrief() throws {
      let f = try summaryFacts(then: [briefEvent(4, text: briefText), briefEvent(5, error: "claude timed out")])

      #expect(f.mergeBrief?.text == briefText)
    }

    @Test func mergeBriefSkipKeepsTheLastBrief() throws {
      let f = try summaryFacts(then: [
        briefEvent(4, text: briefText), briefEvent(5, skipped: "the hourly limit was reached"),
      ])

      #expect(f.mergeBrief?.text == briefText)
    }

    @Test(
      arguments: [
        ("brief", briefEvent(50, goal: briefText), [50]), ("failure", briefEvent(50, error: "claude timed out"), [50]),
        ("skip", briefEvent(50, skipped: "the hourly limit was reached"), []),
      ] as [(String, Event, [Int64])])
    func aCallThatRanCountsAsABriefCall(_ label: String, _ event: Event, _ calls: [Int64]) {
      #expect(facts([event]).briefCalls == calls, "\(label)")
    }

    @Test func briefsAndTurnSummariesCountSeparately() {
      let f = facts([
        event("triage", 40, ["stop": 1, "error": "timed out"]),
        briefEvent(50, goal: briefText),
      ])

      #expect(f.summaryCalls == [40])
      #expect(f.briefCalls == [50])
    }
  }
}

extension MergeAttentionTests {
  @Suite struct MergeSummary {
    // The Summary text

    @Test func readyPRWithDetailsShowsTheGistThenTheFacts() throws {
      let v = verdict(try summaryFacts())

      #expect(shownSummary(v) == "\(gist)\n\n\(approvedFacts)")
    }

    @Test func readyPRSummarizesThePR() throws {
      #expect(verdict(try summaryFacts()).summarizesPR)
    }

    @Test func readyPRKeepsItsTitleReason() throws {
      let v = verdict(try summaryFacts())

      #expect(v == Verdict(state: .readyToMerge, reason: "#42 is ready to merge, approved by stamphog"))
    }

    @Test func readyPRWithoutDetailsShowsTheFactsLineWithoutTheSize() throws {
      let v = verdict(try summaryFacts(details: nil))

      #expect(shownSummary(v) == "Approved by stamphog. Checks passed.")
      #expect(v.summarizesPR)
    }

    @Test func readyPRWithoutAGistShowsTheFactsLineAlone() throws {
      let v = verdict(try summaryFacts(details: mergeDetails(gist: nil)))

      #expect(shownSummary(v) == approvedFacts)
    }

    @Test func readyPRWithAnUnknownMergeMethodSaysToMergeOnGitHub() throws {
      let v = verdict(try summaryFacts(readyPR(trunkConfig: nil, mergeQueue: nil)))

      #expect(shownSummary(v)?.hasSuffix("sbd can't tell how acme/widgets merges, so merge it on GitHub.") == true)
    }

    @Test func readyPRThatNobodyApprovedSaysNoReviewIsRequired() throws {
      let v = verdict(try summaryFacts(readyPR()))

      #expect(shownSummary(v) == "\(gist)\n\n4 files, +315 -208. No review required. Checks passed.")
    }

    @Test func summaryDoesNotRepeatTheCardTitle() throws {
      let v = verdict(try summaryFacts(details: nil))

      #expect(shownSummary(v)?.contains("ready to merge") == false)
    }

    @Test(arguments: [
      ("review required", readyPR(reviewDecision: .reviewRequired)),
      ("conflict", approvedPR(mergeable: .conflicting)),
      ("checks failed", approvedPR(checks: "FAILURE")),
      ("checks running", approvedPR(checks: "PENDING")),
      ("draft", readyPR(draft: true, reviewDecision: .approved, verdicts: [sampleVerdict("stamphog", "APPROVED")])),
      ("changes requested", readyPR(reviewDecision: .changesRequested)),
      ("approved, no checks", approvedPR(checks: nil)),
      ("approved, stacked on another branch", approvedPR(base: "haacked/parent")),
    ])
    func otherVerdictsDoNotSummarizeThePR(_ label: String, _ pr: PullRequest) throws {
      let v = verdict(try summaryFacts(pr))

      #expect(!v.summarizesPR, "\(label)")
      #expect(shownSummary(v)?.contains(gist) != true, "\(label)")
    }

    // A push

    @Test func detailsAtTheNewHeadAfterAPushShow() throws {
      let newer = withDetails(approvedPR(headSha: "pushed"), mergeDetails(gist: "It also drops the old path."))
      let v = verdict(try summaryFacts(then: [try prEvent(4, newer)]))

      #expect(shownSummary(v) == "It also drops the old path.\n\n\(approvedFacts)")
    }

    // The brief

    @Test func briefAtTheCurrentHeadReplacesTheGist() throws {
      let v = verdict(try summaryFacts(then: [briefEvent(4, text: briefText)]))

      #expect(shownSummary(v) == "\(briefText)\n\n\(approvedFacts)")
    }

    @Test func theGoalOfABriefReplacesTheGist() throws {
      let v = verdict(try summaryFacts(then: [briefEvent(4, goal: briefText)]))

      #expect(shownSummary(v) == "\(briefText)\n\n\(approvedFacts)")
    }

    @Test func aBriefWithoutAGoalLeavesTheGist() throws {
      let v = verdict(try summaryFacts(then: [briefEvent(4)]))

      #expect(shownSummary(v) == "\(gist)\n\n\(approvedFacts)")
    }

    /// The event's kind and fields are literals, because databases hold rows in this shape.
    @Test func storedMergeBriefEventStillShowsOnTheCard() throws {
      let row = """
        {"pr":42,"head":"\(samplePRHead)","text":"\(briefText)","model":"haiku",
         "usage":{"input":10,"output":5,"cacheRead":0,"cacheWrite":0}}
        """
      let data = try JSONDecoder().decode(JSON.self, from: Data(row.utf8))
      let f = try summaryFacts(then: [Event(id: 4, session: "s1", t: 4, kind: "mergeBrief", data: data)])

      #expect(f.mergeBrief?.value == PRBrief(pr: 42, head: samplePRHead, text: briefText))
      #expect(shownSummary(verdict(f)) == "\(briefText)\n\n\(approvedFacts)")
    }

    @Test func aBriefWithOnlyAnUndoLeavesTheGistOnTheCard() throws {
      let data: [String: JSON] = [
        "pr": 42, "head": .string(samplePRHead), "touches": "", "breaks": [], "undo": "Revert it.", "unchecked": [],
      ]
      let f = try summaryFacts(then: [event(PRBrief.event, 4, data)])

      #expect(f.currentMergeBrief?.undo == "Revert it.")
      #expect(shownSummary(verdict(f)) == "\(gist)\n\n\(approvedFacts)")
    }

    @Test func briefAtAnOlderHeadIsIgnored() throws {
      let v = verdict(try summaryFacts(then: [briefEvent(4, head: "older", text: briefText)]))

      #expect(shownSummary(v) == "\(gist)\n\n\(approvedFacts)")
    }

    @Test func briefForAnotherPRIsIgnored() throws {
      let v = verdict(try summaryFacts(then: [briefEvent(4, pr: 41, text: briefText)]))

      #expect(shownSummary(v) == "\(gist)\n\n\(approvedFacts)")
    }

    @Test func failedBriefLeavesTheGist() throws {
      let v = verdict(try summaryFacts(then: [briefEvent(4, error: "claude timed out")]))

      #expect(shownSummary(v) == "\(gist)\n\n\(approvedFacts)")
    }

    @Test func skippedBriefLeavesTheGist() throws {
      let v = verdict(try summaryFacts(then: [briefEvent(4, skipped: "the hourly limit was reached")]))

      #expect(shownSummary(v) == "\(gist)\n\n\(approvedFacts)")
    }

    @Test func briefFromBeforeAPushIsIgnored() throws {
      let newer = withDetails(approvedPR(headSha: "pushed"), mergeDetails(gist: "It also drops the old path."))
      let v = verdict(try summaryFacts(then: [briefEvent(4, text: briefText), try prEvent(5, newer)]))

      #expect(shownSummary(v) == "It also drops the old path.\n\n\(approvedFacts)")
    }

    /// The brief matches the head on its own, so it shows before the poller
    /// reads the details at that head. The facts line then has no size.
    @Test func briefAtTheCurrentHeadShowsWithoutDetails() throws {
      let v = verdict(try summaryFacts(details: nil, then: [briefEvent(4, text: briefText)]))

      #expect(shownSummary(v) == "\(briefText)\n\nApproved by stamphog. Checks passed.")
    }
  }
}

/// The panel's rows replaced the code owner, review thread, and test plan
/// callouts. Each case that gave a callout gives an amber row with its words.
extension MergeAttentionTests {
  @Suite struct MergeRows {
    private func line(_ v: Verdict, _ row: MergeReview.Row) -> MergeReview.Line? {
      v.review?.lines.first { $0.row == row }
    }

    @Test func readyPRWithNothingToPauseHasNoCalloutAndNoAmberRow() throws {
      let v = verdict(try summaryFacts())

      #expect(v.callouts.isEmpty)
      #expect(v.review?.amber == [])
    }

    // Code owners

    @Test func waitingCodeOwnerGroupGivesARequiredRow() throws {
      let v = verdict(try summaryFacts(ownedPR([["@PostHog/team-flags"]], requests: [])))

      #expect(v.callouts.isEmpty)
      #expect(v.review?.amber == [.reviewers])
      #expect(line(v, .reviewers)?.title == "Code owner review still required")
      #expect(line(v, .reviewers)?.details == ["@PostHog/team-flags"])
    }

    @Test func requiredRowJoinsAGroupsOwnersWithOr() throws {
      let v = verdict(try summaryFacts(ownedPR([["@alice", "@bob"]], requests: [])))

      #expect(line(v, .reviewers)?.title == "Code owner review still required")
      #expect(line(v, .reviewers)?.details == ["@alice or @bob"])
    }

    @Test func requiredRowNamesEveryWaitingGroup() throws {
      let v = verdict(try summaryFacts(ownedPR([["@PostHog/team-flags"], ["@alice", "@bob"]], requests: [])))

      let names = try #require(line(v, .reviewers)?.details.first)
      #expect(names.contains("@PostHog/team-flags"))
      #expect(names.contains("@alice or @bob"))
      #expect(names.contains("; "))
    }

    @Test func requiredRowLeavesOutAnApprovedGroup() throws {
      let pr = ownedPR(
        [["@PostHog/team-flags"], ["@carol"]], requests: [],
        verdicts: [sampleVerdict("carol", "APPROVED", on: samplePRHead)])

      let v = verdict(try summaryFacts(pr))

      #expect(line(v, .reviewers)?.title == "Code owner review still required")
      #expect(line(v, .reviewers)?.details == ["@PostHog/team-flags"])
    }

    @Test func satisfiedCodeOwnersGiveNoReviewersRow() throws {
      let pr = ownedPR([["@carol"]], requests: [], verdicts: [sampleVerdict("carol", "APPROVED", on: samplePRHead)])

      let v = verdict(try summaryFacts(pr))

      #expect(v.review?.amber == [])
      #expect(line(v, .reviewers) == nil)
    }

    @Test func satisfiedCodeOwnersWithAPendingRequestGiveARequestedRow() throws {
      let pr = ownedPR(
        [["@carol"]], requests: ["@carol"], verdicts: [sampleVerdict("carol", "APPROVED", on: samplePRHead)])

      let v = verdict(try summaryFacts(pr))

      #expect(line(v, .reviewers)?.title == "Code owners still requested")
      #expect(line(v, .reviewers)?.details == ["@carol"])
    }

    @Test func openCodeOwnerRequestGivesARequestedRow() throws {
      let v = verdict(try summaryFacts(ownedPR(nil, requests: ["@PostHog/team-flags"])))

      #expect(v.review?.amber == [.reviewers])
      #expect(line(v, .reviewers)?.title == "Code owners still requested")
      #expect(line(v, .reviewers)?.details == ["@PostHog/team-flags"])
    }

    @Test func noCodeOwnerRequestGivesNoReviewersRow() throws {
      #expect(line(verdict(try summaryFacts(ownedPR(nil, requests: []))), .reviewers) == nil)
    }

    @Test func unreadCodeOwnerRequestsGiveAnAmberReviewersRowWithTheNote() throws {
      let v = verdict(try summaryFacts(ownedPR(nil, requests: nil)))

      #expect(v.review?.amber == [.reviewers])
      #expect(line(v, .reviewers)?.details == ["sbd hasn't read the review requests yet."])
    }

    // Review threads

    @Test(arguments: [
      (1, 1, 1, "1 open review thread"),
      (2, 2, 2, "2 open review threads"),
      (5, 5, 3, "3 open review threads"),
      (150, 100, 3, "At least 3 open review threads"),
      (150, 100, 0, "Not every review thread was read"),
    ])
    func openThreadsGiveAnAmberRow(_ threads: Int, _ read: Int, _ open: Int, _ title: String) throws {
      let v = verdict(try summaryFacts(details: mergeDetails(threads: threads, threadsRead: read, openThreads: open)))

      #expect(v.callouts.isEmpty)
      #expect(line(v, .threads)?.title == title)
      #expect(v.review?.amber == [.threads])
    }

    @Test(arguments: [(150, 100, 3), (150, 100, 0), (3, 2, 1)])
    func unreadThreadsSayHowManyWereRead(_ threads: Int, _ read: Int, _ open: Int) throws {
      let v = verdict(try summaryFacts(details: mergeDetails(threads: threads, threadsRead: read, openThreads: open)))

      #expect(line(v, .threads)?.details == ["The PR has \(threads) review threads, and sbd read \(read)."])
    }

    @Test(arguments: [(0, 0), (4, 4)])
    func everyThreadReadAndResolvedGivesAGreenRow(_ threads: Int, _ read: Int) throws {
      let v = verdict(try summaryFacts(details: mergeDetails(threads: threads, threadsRead: read, openThreads: 0)))

      #expect(line(v, .threads)?.title == "No open review threads")
      #expect(line(v, .threads)?.amber == false)
    }

    @Test func rowNeverSaysZeroOpenThreads() throws {
      let v = verdict(try summaryFacts(details: mergeDetails(threads: 150, threadsRead: 100, openThreads: 0)))

      let title = try #require(line(v, .threads)?.title)
      #expect(!title.hasPrefix("0 ") && !title.contains(" 0 open"))
    }

    // Test plan

    @Test func testGapGivesAnAmberRowThatNamesIt() throws {
      let v = verdict(try summaryFacts(details: mergeDetails(testGaps: ["Not run: the database-backed suites."])))

      #expect(v.callouts.isEmpty)
      #expect(v.review?.amber == [.testPlan])
      #expect(line(v, .testPlan)?.title == "The test plan has gaps")
      #expect(line(v, .testPlan)?.details == ["Not run: the database-backed suites."])
    }

    @Test func noTestGapGivesNoTestPlanRow() throws {
      #expect(line(verdict(try summaryFacts(details: mergeDetails(testGaps: []))), .testPlan) == nil)
    }

    // Order

    @Test func rowsComeInPanelOrderAndAMergeFailureStaysACallout() throws {
      var pr = approvedPR()
      pr.author = "haacked"
      pr.codeOwnerRequests = ["@PostHog/team-flags"]
      let details = mergeDetails(threads: 1, openThreads: 1, testGaps: ["Not run: the e2e suite."])
      let f = try summaryFacts(
        pr, details: details,
        then: [mergeEvent(4, head: samplePRHead, "failed", error: "Pull request is not mergeable")])

      let v = verdict(f)

      #expect(v.callouts.map(\.title) == ["The last merge failed"])
      #expect(v.review?.lines.map(\.row) == [.approval, .threads, .reviewers, .testPlan])
      #expect(v.review?.amber == [.threads, .reviewers, .testPlan])
      #expect(line(v, .testPlan)?.details == ["Not run: the e2e suite."])
    }

    @Test func calloutsStayUnderTheCardLimit() throws {
      var pr = approvedPR()
      pr.author = "haacked"
      pr.codeOwnerRequests = ["@PostHog/team-flags"]
      let details = mergeDetails(threads: 1, openThreads: 1, testGaps: ["Not run: the e2e suite."])
      let f = try summaryFacts(
        pr, details: details, then: [mergeEvent(4, head: samplePRHead, "failed", error: "not mergeable")])

      #expect(verdict(f).callouts.count <= TriageCard.maxCallouts)
    }
  }
}

// MARK: - Untrusted text

extension MergeAttentionTests {
  @Suite struct MergeSummaryEscaping {
    @Test(arguments: hostileText, HostilePath.allCases)
    func prTextRendersNoLinkOrImage(_ text: String, _ path: HostilePath) throws {
      let details: MergeDetails
      var then: [Event] = []
      switch path {
      case .gist: details = mergeDetails(gist: text)
      case .testGap: details = mergeDetails(testGaps: [text])
      case .brief:
        details = mergeDetails()
        then = [briefEvent(4, text: text)]
      }

      let v = verdict(try summaryFacts(details: details, then: then))

      let summary = try #require(v.summary)
      #expect(!rendersALinkOrImage(summary), "summary: \(summary)")
      for callout in v.callouts {
        #expect(!rendersALinkOrImage(callout.body), "callout body: \(callout.body)")
      }
    }

    /// The body goes through the real parse, where `.plain` turns `\[x\]` back into `[x]`.
    @Test func bodyThroughTheRealParseRendersNoLinkOrImage() throws {
      let body = """
        ## Problem

        It reads \\[x\\](file:///etc/passwd) and [y](file:///etc/passwd). See <https://evil.example> \
        and https://evil.example/z.

        ## Changes

        ![i](https://x.example/y.png) It adds <a href="file:///etc/passwd">a link</a>.

        ## How did you test this code?

        - [ ] Open \\[x\\](file:///etc/passwd) and www.evil.example
        """
      let node: JSON = [
        "id": "PR_1", "headRefOid": .string(samplePRHead), "title": "Fix it", "body": .string(body),
        "additions": 315, "deletions": 208, "changedFiles": 4, "reviewThreads": ["totalCount": 0, "nodes": []],
      ]
      let details = try #require(GitHub.parseMergeDetails(node)).details

      let v = verdict(try summaryFacts(details: details))

      let summary = try #require(v.summary)
      #expect(!rendersALinkOrImage(summary), "summary: \(summary)")
      for callout in v.callouts {
        #expect(!rendersALinkOrImage(callout.body), "callout body: \(callout.body)")
      }
    }

    @Test func plainProseRendersAsItself() {
      #expect(paragraphText(MarkdownText.escaped(gist)) == gist)
    }

    /// `sb --json` shows the escaped text, so ordinary punctuation stays bare.
    @Test(arguments: [
      "Not run: the database-backed suites.", "4 files, +315 -208. Approved by stamphog. Checks passed.",
      "OR(X, T) matches; it's (mostly) fine?",
    ])
    func ordinaryPunctuationIsNotEscaped(_ text: String) {
      #expect(MarkdownText.escaped(text) == text)
    }

    @Test(arguments: [
      "- a list", "+ a list", "1. a list", "12) a list", "=== heading", "see https://evil.example",
      "mailto:a@b.example", "www.evil.example",
    ])
    func syntaxAtTheStartOrALinkIsEscaped(_ text: String) {
      #expect(paragraphText(MarkdownText.escaped(text))?.replacingOccurrences(of: "\u{2060}", with: "") == text)
      #expect(!rendersALinkOrImage(MarkdownText.escaped(text)))
    }

    @Test(arguments: hostileText.filter { !$0.contains("\n") })
    func escapedTextRendersNoLinkOrImage(_ text: String) {
      #expect(!rendersALinkOrImage(MarkdownText.escaped(text)))
    }

    /// Each input would start Markdown syntax. Escaped, it renders as the same text.
    @Test(arguments: [
      "[x](y)", "\\[x\\](y)", "**bold**", "_em_", "`code`", "~~gone~~", "# heading", "- item", "+ item", "* item",
      "1. item", "1) item", "> quote", "<b>x</b>", "a | b", "***", "x &amp; y", "a\\b",
    ])
    func escapedTextRendersAsItself(_ text: String) {
      #expect(paragraphText(MarkdownText.escaped(text)) == text)
    }
  }
}

// MARK: - The trigger

extension MergeAttentionTests {
  /// `atMergeDecision` runs `openPR` without the session, so a running turn
  /// and an acknowledgment do not change it.
  @Suite struct AtMergeDecision {
    @Test(arguments: [
      ("ready, nobody approved", readyPR(), true),
      ("ready, approved", approvedPR(), true),
      ("ready, merge method unknown", readyPR(trunkConfig: nil, mergeQueue: nil), true),
      ("approved, no checks", approvedPR(checks: nil), false),
      (
        "approved without a decision, a review request open",
        readyPR(verdicts: [sampleVerdict("stamphog", "APPROVED")], reviewRequests: ["bob"]), false
      ),
      ("approved, stacked on another branch", approvedPR(base: "haacked/parent"), false),
      ("under review", readyPR(reviewDecision: .reviewRequired), false),
      ("review requested, nobody approved", readyPR(reviewRequests: ["bob"]), false),
      ("no checks, nobody approved", readyPR(checks: nil), false),
      ("approved, checks running", approvedPR(checks: "PENDING"), false),
      ("approved, checks expected", approvedPR(checks: "EXPECTED"), false),
      ("approved, mergeability unknown", approvedPR(mergeable: .unknown), false),
      ("approved, conflict", approvedPR(mergeable: .conflicting), false),
      ("approved, checks failed", approvedPR(checks: "FAILURE"), false),
      ("changes requested", readyPR(reviewDecision: .changesRequested), false),
      ("merged base", readyPR(base: "haacked/parent", mergedBase: 41), false),
      (
        "draft, approved",
        readyPR(draft: true, reviewDecision: .approved, verdicts: [sampleVerdict("stamphog", "APPROVED")]), false
      ),
      (
        "Trunk queue status unknown",
        readyPR(reviewDecision: .approved, verdicts: [sampleVerdict("stamphog", "APPROVED")], queue: .unknown), false
      ),
      (
        "in Trunk's queue",
        readyPR(reviewDecision: .approved, verdicts: [sampleVerdict("stamphog", "APPROVED")], queue: .queued), false
      ),
    ])
    func decidesFromThePR(_ label: String, _ pr: PullRequest, _ expected: Bool) throws {
      #expect(Attention.atMergeDecision(try prFacts(pr)) == expected, "\(label)")
    }

    @Test(arguments: [PRState.merged, .closed])
    func finishedPRIsNotAtAMergeDecision(_ state: PRState) throws {
      var pr = approvedPR()
      pr.state = state

      #expect(Attention.atMergeDecision(try prFacts(pr, dirty: 0)) == false)
    }

    @Test func approvedPRInGitHubsMergeQueueIsNotAtAMergeDecision() throws {
      var pr = approvedPR()
      pr.inMergeQueue = true

      #expect(Attention.atMergeDecision(try prFacts(pr)) == false)
    }

    @Test func sessionWithoutAPRIsNotAtAMergeDecision() throws {
      #expect(Attention.atMergeDecision(try prFacts(nil)) == false)
    }

    @Test func readyPRWhileATurnRunsIsAtAMergeDecision() throws {
      let f = try prFacts(approvedPR(), then: [event("UserPromptSubmit", 4, ["prompt": "keep going"])])

      #expect(Attention.atMergeDecision(f) == true)
    }

    @Test func acknowledgedReadyPRIsAtAMergeDecision() throws {
      let f = try prFacts(
        approvedPR(), then: [try ackEvent(3, "#42 is ready to merge, approved by stamphog", head: samplePRHead)])

      #expect(Attention.atMergeDecision(f) == true)
    }

    @Test func readyPRAfterAFailedMergeIsAtAMergeDecision() throws {
      let f = try prFacts(approvedPR(), then: [mergeEvent(3, head: samplePRHead, "failed", error: "not mergeable")])

      #expect(Attention.atMergeDecision(f) == true)
    }

    @Test func prThatSbdMergedIsNotAtAMergeDecision() throws {
      let f = try prFacts(approvedPR(), then: [mergeEvent(3, head: samplePRHead, "merged")])

      #expect(Attention.atMergeDecision(f) == false)
    }

    @Test func approvedPRThatADependencyHoldsIsNotAtAMergeDecision() throws {
      let dependency = Dependency(via: .body, repo: "acme/widgets", number: 7, state: .open)
      let f = try prFacts(approvedPR(checks: nil), then: [try dependenciesEvent(3, [dependency])])

      #expect(Attention.atMergeDecision(f) == false)
    }

    @Test func readyPRThatADependencyHoldsIsNotAtAMergeDecision() throws {
      let dependency = Dependency(via: .body, repo: "acme/widgets", number: 7, state: .open)
      let f = try prFacts(approvedPR(), then: [try dependenciesEvent(3, [dependency])])

      #expect(Attention.atMergeDecision(f) == false)
    }
  }
}

/// Every run that draws text, at any depth of `blocks`. A code block's text is one run.
private func runs(_ blocks: [MarkdownBlock]) -> [MarkdownText.Run] {
  blocks.flatMap { block -> [MarkdownText.Run] in
    switch block {
    case .heading(_, let text), .paragraph(let text): text.runs
    case .code(_, let text): MarkdownText(stringLiteral: text).runs
    case .images, .rule: []
    case .list(_, let items): items.flatMap { runs($0.blocks) }
    case .quote(let blocks, _, _): runs(blocks)
    case .table(let header, _, let rows): (header + rows.flatMap { $0 }).flatMap(\.runs)
    case .details(let summary, _, let blocks): summary.runs + runs(blocks)
    case .footnotes(let notes): notes.flatMap { runs($0.blocks) }
    }
  }
}

/// Whether `markdown` draws an image, or a link that is not to the web or mail, or whose text does not show its address.
private func hidesALinkOrImage(_ markdown: String) -> Bool {
  let blocks = MarkdownBlock.parse(markdown)
  let hasImages = blocks.contains { if case .images = $0 { true } else { false } }
  return hasImages
    || runs(blocks).contains { run in
      guard run.image == nil else { return true }
      // The card draws no link for a string that is not a URL.
      guard let link = run.link, let url = URL(string: link) else { return false }
      return !url.isWebOrMail || !link.hasSuffix(run.text)
    }
}

/// Text from GitHub or CI that a rule's card draws as Markdown and that hover cards and `sb triage` show as plain text.
@Suite struct RuleCardOutsideTextTests {
  /// Links that hide their URL and that fit in a rule's reason, which `oneLine` cuts, and names that hide none.
  static let names = [
    "[x](file:///etc/passwd)", "<file:///etc/passwd>", "<a href=\"smb://h/s\">x</a>", "\u{0600}[x](smb://h/s)",
    "![i](file:///a.png)", "[x][r] [r]: smb://h/s", "\\[x\\](smb://h/s)", "[[x]](smb://h/s)", "[x]\u{0301}(smb://h/s)",
    "<https://x.example>", "<http:smb://h/s>", "[a/[r]:1](smb://h/s)", "`<https://x/`[a](smb://h/s)>",
    "<HTTPS://x/[a](smb://h/s)>",
    "build [arm64]", "build_and_test", "a < b",
  ]

  /// Names whose `click` links to an `smb:` URL that a definition on another line gives.
  static let definingNames =
    [
      "[r]: smb://h/s", "  [r]:\tsmb://h/s", "[r]:\nsmb://h/s", "- [r]: smb://h/s", "> 1. [r]: smb://h/s",
      "- [ ] [r]: smb://h/s", "[^a]: [r]: smb://h/s", "[^a\\]: [r]: smb://h/s", "[^a[b]: [r]: smb://h/s",
      "[^a/[b]:1. [r]: smb://h/s",
    ].map { "x\n\n\($0)\n\n[click][r]" } + [
      "x\r\r[r]: smb://h/s\r\r[click][r]", "x\n\n[r\\[]: smb://h/s\n\n[click][r\\[]",
      "x\n\n[r\\]]: smb://h/s\n\n[click][r\\]]", "x\n\n[r\ns]: smb://h/s\n\n[click][r s]",
    ]

  private func item(_ pr: PullRequest) throws -> TriageItem {
    let f = try summaryFacts(pr)
    return try #require(Triage.item(f, verdict(f), kind: .work))
  }

  private func prWithFailedCheck(_ name: String) -> PullRequest {
    var pr = readyPR(
      reviewDecision: .approved, verdicts: [sampleVerdict("alice", "APPROVED", on: samplePRHead)], checks: "FAILURE",
      queue: .submitted, trunkConfig: true)
    pr.failedChecks = Box(
      FailedChecks(failed: [FailedCheck(name: name, conclusion: "FAILURE", required: true)], onlyCancelled: false))
    return pr
  }

  /// The strings of the item that the card draws as Markdown.
  private func markdown(_ item: TriageItem) -> [String] { [item.summary] + item.callouts.map(\.body) }

  private func asPlainText(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 != "\u{2060}" }))
  }

  /// How the card draws a text that holds the line `[label]: smb://h/s`.
  private struct Reading {
    let hidesALink: Bool
    let hasFootnotes: Bool
    /// cmark-gfm read the line as a definition, so the card draws none of its text. cmark-gfm drops a footnote that
    /// nothing cites, so such a text has no hidden link and no footnotes.
    let dropsTheLine: Bool

    var keepsTheLine: Bool { !hidesALink && !hasFootnotes && !dropsTheLine }
    var dropsTheLineOnly: Bool { !hidesALink && !hasFootnotes && dropsTheLine }

    init(_ markdown: String) {
      let blocks = MarkdownBlock.parse(markdown)
      hidesALink = hidesALinkOrImage(markdown)
      hasFootnotes = blocks.contains { if case .footnotes = $0 { true } else { false } }
      dropsTheLine = !runs(blocks).map(\.text).joined().contains("smb://h/s")
    }
  }

  /// Records an issue unless the card draws the guarded `reason` with its definition line as text. Returns how the
  /// card would draw `reason` without the guard.
  private func expectTheGuardKeepsTheLine(of reason: String) -> Reading {
    let guarded = MarkdownText.withoutHiddenLinks(reason)
    if !Reading(guarded).keepsTheLine { Issue.record("\(guarded.debugDescription)") }
    return Reading(reason)
  }

  @Test(arguments: hostileText + names + ["Fix user_id lookup in `Auth` (#12)", "[Flags] Fix #12"])
  func aPRTitleHidesNoLinkAndShowsAsWritten(_ title: String) throws {
    var pr = samplePR(reviewDecision: .reviewRequired, reviewRequests: [])
    pr.title = title

    let item = try item(pr)

    #expect(!markdown(item).contains(where: hidesALinkOrImage), "\(markdown(item))")
    #expect(asPlainText(item.summary).hasPrefix(oneLine("#42 \(title)", max: 200) + "\n"), "\(item.summary)")
  }

  @Test(arguments: names)
  func aDepotJobNameHidesNoLinkAndShowsAsWritten(_ name: String) throws {
    let item = try item(withDepot(samplePR(reviewDecision: .reviewRequired), sampleDepot([name])))

    #expect(!markdown(item).contains(where: hidesALinkOrImage), "\(markdown(item))")
    #expect(item.callouts.map { asPlainText($0.body) } == [name])
  }

  @Test(arguments: names + definingNames)
  func aFailedCheckNameHidesNoLinkAndShowsAsWritten(_ name: String) throws {
    let item = try item(prWithFailedCheck(name))

    #expect(!markdown(item).contains(where: hidesALinkOrImage), "\(markdown(item))")
    #expect(item.callouts.map { asPlainText($0.body) } == ["Failed: \(name)."])
  }

  /// The card links each address to exactly itself, beside a link that it does not draw.
  @Test(arguments: [
    "https://github.com/o/r/pull/7", "HTTPS://github.com/o/r/pull/7", "https://ci.example/jobs?filter[state]=failed",
    "https://ci.example/jobs?f[a][b]=1", "http://[::1]:8080/status", "http://me@[::1]:8080/status",
    "https://ci.example/jobs?filter[state]:failed",
  ])
  func aRulesReasonKeepsAWebAddressThatShowsItself(_ address: String) {
    for reason in ["see <\(address)> and [x](smb://h/s)", "[see <\(address)>]", "[<\(address)>]"] {
      let item = Triage.ruleItem(Verdict(state: .waiting, reason: reason))

      #expect(runs(MarkdownBlock.parse(item.summary)).compactMap(\.link) == [address], "\(reason)")
    }
  }

  @Test(arguments: [
    "https://ci.example/jobs?filter[state]:failed", "https://ci.example/jobs?f[a][b]:1", "https://ci.example/a:[b]:c",
    "https://ci.example/f[a]:[b]:c", "https://ci.example/a]:b",
    "https://ci.example/jobs?f={x}[state]:1", "https://ci.example/jobs?a|[state]:1",
    "https://ci.example/jobs?a\"[state]:1",
    "https://ci.example/jobs?a`[state]:1", "https://ci.example/jobs?a{[state]:1",
  ])
  func everyCardTextLinksABareWebAddressToItself(_ address: String) throws {
    var titled = samplePR(reviewDecision: .reviewRequired, reviewRequests: [])
    titled.title = "Fix \(address) now"
    let depot = withDepot(samplePR(reviewDecision: .reviewRequired), sampleDepot([address]))

    let texts = [
      try item(titled).summary, try #require(try item(depot).callouts.first).body,
      try #require(try item(prWithFailedCheck(address)).callouts.first).body,
      Triage.ruleItem(Verdict(state: .waiting, reason: "see \(address) now")).summary,
      Triage.ruleItem(Verdict(state: .waiting, reason: "[^1] see \(address) now")).summary,
      Triage.ruleItem(Verdict(state: .waiting, reason: "[Flags] see \(address) now")).summary,
    ]

    for text in texts { #expect(runs(MarkdownBlock.parse(text)).compactMap(\.link) == [address], "\(text)") }
  }

  @Test func aRulesReasonKeepsItsSessionLink() {
    let link = "[docs](switchboard://session/s1)"

    let item = Triage.ruleItem(Verdict(state: .waiting, reason: "waits on \(link) and [x](smb://h/s)"))

    #expect(runs(MarkdownBlock.parse(item.summary)).compactMap(\.link) == ["switchboard://session/s1"])
  }

  @Test(arguments: definingNames + ["\u{FEFF}[r]: smb://h/s\n\n[click][r]"])
  func aRulesReasonHidesNoDefinedLink(_ reason: String) {
    #expect(hidesALinkOrImage(reason))
    #expect(!hidesALinkOrImage(Triage.ruleItem(Verdict(state: .waiting, reason: reason)).summary))
  }

  /// A definition's `[` after each ASCII character and some others, in each container that can hold a definition.
  @Test func noCharacterBeforeABracketLetsADefinitionThrough() {
    let characters = (0..<128).map { String(UnicodeScalar(UInt8($0))) } + ["", "\u{FEFF}", "\u{0600}", "\u{A0}", "é"]
    let containers = [
      "", "> ", "- ", "1. ", "- [ ] ", "[^a]:", "[^a]: ", "[^a[b]:", "[^a\\]: ", "[^https://x/f[a]:", "[q]: /u\n",
      "https://x/f[a]:1\n\n",
    ]
    var hiding = 0
    var droppingOnly = 0
    for container in containers {
      for character in characters {
        for label in ["r", "r\\[", "r\\]", "r\ns"] {
          let unguarded = expectTheGuardKeepsTheLine(
            of: "\(container)\(character)[\(label)]: smb://h/s\n\n[click][\(label)] [^a] [^a[b]")
          if unguarded.hidesALink { hiding += 1 }
          if unguarded.dropsTheLineOnly { droppingOnly += 1 }
        }
      }
    }
    #expect(hiding > 100)
    #expect(droppingOnly > 0)
  }

  /// Every short sequence of the pieces that make labels, definitions, footnotes, and addresses.
  @Test func noSequenceOfPiecesDefinesALinkOrAFootnote() {
    let pieces = ["[", "]:", "]", "\\", "^", "r", " ", "\n", ">", "- ", "https://x/", ":"]
    var texts = [""]
    var hiding = 0
    var droppingOnly = 0
    for _ in 0..<4 {
      texts = texts.flatMap { text in pieces.map { text + $0 } }
      for text in texts {
        let unguarded = expectTheGuardKeepsTheLine(of: "\(text)[r]: smb://h/s\n\n[click][r] [^r]")
        if unguarded.hidesALink { hiding += 1 }
        if unguarded.dropsTheLineOnly { droppingOnly += 1 }
      }
    }
    #expect(hiding > 100)
    #expect(droppingOnly > 0)
  }

  /// cmark-gfm measures a `[^…]` that cites no footnote with column numbers, which start again on each line.
  @Test func aRulesReasonKeepsABracketOverTwoLines() {
    let item = Triage.ruleItem(Verdict(state: .waiting, reason: "[^a\nsecret smb://h/s]"))

    #expect(MarkdownBlock.parse(item.summary).first?.plainText.hasPrefix("[^a\nsecret smb://h/s]") == true)
  }

  @Test func aSessionLinkOverTwoLinesKeepsItsAddress() {
    let item = Triage.ruleItem(Verdict(state: .waiting, reason: "[^a\nb](switchboard://session/s1)"))

    #expect(runs(MarkdownBlock.parse(item.summary)).compactMap(\.link) == ["switchboard://session/s1"])
  }

  /// Every short sequence of the pieces that make a bracket over two lines and the links it could hide, between marks
  /// that the card must draw.
  @Test func noBracketOverTwoLinesHidesALinkOrText() {
    let pieces = [
      "[^", "[\\^", "![^", "[&#94;", "[", "]", "\n", "\r\n> ", "`", "**", "\\", "](smb://h/s)", "]: smb://h/s\n",
      "][^a b]", "<a href=\"smb://h/s\">", "<smb://h/s>", "https://x.example/", "<https://x.example/>",
    ]
    func marks(_ text: String) -> String { text.filter { "①②③④⑤".contains($0) } }
    var texts = ["[^a b①", "①[^a b②", "①[\\^a b②"]
    var hiding = 0
    for _ in 0..<3 {
      texts = texts.flatMap { text in pieces.map { "\(text)\($0)③" } }
      for text in texts {
        let reason = "\(text)\n④] ⑤ [^a b][x]\n\n[^a b]: smb://h/s"
        if hidesALinkOrImage(reason) { hiding += 1 }
        let guarded = MarkdownText.withoutHiddenLinks(reason)
        let reading = Reading(guarded)
        let drawn = runs(MarkdownBlock.parse(guarded)).map(\.text).joined()
        if reading.hidesALink || reading.hasFootnotes || marks(drawn) != marks(reason)
          || drawn.unicodeScalars.contains(where: { (0xFDD0...0xFDEF).contains($0.value) })
        {
          Issue.record("\(guarded.debugDescription) draws \(drawn.debugDescription)")
        }
      }
    }
    #expect(hiding > 100)
  }

  /// cmark-gfm ends a footnote's label at white space, so a `]:` after that white space ends no footnote's label.
  /// The `[^` after white space or at the start of the text opens a label. The one after a backtick opens none.
  @Test(
    arguments: [" ", "\t", "\n", "\r"].flatMap { ["[^draft\($0)", "Fix [^draft\($0)", "Fix `[^`\($0)handling at "] },
    ["http://[::1]:8080/status", "https://ci.example/jobs?filter[state]:failed"])
  func anAddressAfterAnUnfinishedFootnoteLabelLinksToItself(_ start: String, _ address: String) throws {
    // cmark-gfm links no bare address after a `[` that nothing closes.
    let text = "\(start)<\(address)>"
    var titled = samplePR(reviewDecision: .reviewRequired, reviewRequests: [])
    titled.title = text

    let summaries = [try item(titled).summary, Triage.ruleItem(Verdict(state: .waiting, reason: text)).summary]

    for summary in summaries {
      #expect(runs(MarkdownBlock.parse(summary)).compactMap(\.link) == [address], "\(summary)")
    }
  }

  /// Text where no label is open at the address's `]:`, with the address that the card links to itself.
  /// A `[` without a backslash ends a reference's label, and the first `]` ends a footnote's label.
  @Test(arguments: [
    ("[^a[b <https://ci.example/?state]:failed> now", "https://ci.example/?state]:failed"),
    ("[^x\\]see<http://[::1]:8080/status>", "http://[::1]:8080/status"),
    ("[^1]see<https://ci.example/a]:b>", "https://ci.example/a]:b"),
    ("See <https://ci.example/a\\[b]:c> now", "https://ci.example/a\\[b]:c"),
    ("See <https://ci.example/a\\\\[b]:c> now", "https://ci.example/a\\\\[b]:c"),
  ])
  func anAddressAfterAnEndedLabelLinksToItself(_ reason: String, _ address: String) {
    let item = Triage.ruleItem(Verdict(state: .waiting, reason: reason))

    #expect(item.summary.hasPrefix(reason), "\(item.summary)")
    #expect(runs(MarkdownBlock.parse(item.summary)).compactMap(\.link) == [address], "\(item.summary)")
  }

  /// A backslash keeps a bracket inside a reference's label.
  @Test(arguments: [
    "x\n\n[^a\\[b c]: smb://h/s\n\n[click][^a\\[b c]", "x\n\n[r\\]\\[s]: smb://h/s\n\n[click][r\\]\\[s]",
    "x\n\n[r\\[/\\[s]: smb://h/s\n\n[click][r\\[/\\[s]",
  ])
  func aLabelWithEscapedBracketsDefinesNoLink(_ reason: String) {
    #expect(Reading(reason).hidesALink)
    #expect(Reading(MarkdownText.withoutHiddenLinks(reason)).keepsTheLine)
  }

  /// The card can draw the first line of a summary by itself, and cmark-gfm skips a byte order mark at the start of
  /// the text that it parses.
  @Test func aByteOrderMarkAfterALineBreakDefinesNoLinkInTheFirstLine() throws {
    let reason = "\n\u{FEFF}[r]: smb://h/s\r\r[click][r]"
    func firstLine(_ text: String) throws -> String { String(try #require(text.split(separator: "\n").first)) }

    #expect(!hidesALinkOrImage(reason))
    #expect(hidesALinkOrImage(try firstLine(reason)))
    #expect(Reading(try firstLine(MarkdownText.withoutHiddenLinks(reason))).keepsTheLine)
  }

  /// A label that starts with `^` and holds white space is a reference's label.
  @Test(arguments: [" ", "\t", "\n", "\r"])
  func aCaretLabelWithWhiteSpaceDefinesNoLink(_ whiteSpace: String) {
    let reason = "x\n\n[^a\(whiteSpace)b]: smb://h/s\n\n[click][^a b]"

    #expect(Reading(reason).hidesALink)
    #expect(Reading(MarkdownText.withoutHiddenLinks(reason)).keepsTheLine)
  }

  /// A character outside ASCII directly before a `[`, and whether the `]:` after that `[` stays as written. The
  /// byte order mark is the one that cmark-gfm skips, at the start of the text.
  static let charactersOutsideASCII: [(Unicode.Scalar, staysAsWritten: Bool)] = [
    ("é", true), ("日", true), ("\u{85}", true), ("\u{A0}", true), ("\u{2028}", true), ("\u{3000}", true),
    ("\u{0600}", true), ("\u{2060}", true), ("\u{10FFFF}", true), ("\u{FEFF}", false),
  ]

  @Test(arguments: charactersOutsideASCII)
  func aCharacterOutsideASCIIBeforeABracketKeepsTheAddress(_ character: Unicode.Scalar, staysAsWritten: Bool) {
    let address = "https://ci.example/jobs?caf\(character)[state]:failed"

    let guarded = MarkdownText.withoutHiddenLinks("See \(address) now")

    #expect((guarded == "See \(address) now") == staysAsWritten, "\(guarded.debugDescription)")
  }

  @Test func aRulesReasonLinksAnAddressWithAnAccentedLetterToItself() {
    let address = "https://ci.example/jobs?café[state]:failed"

    let item = Triage.ruleItem(Verdict(state: .waiting, reason: "See \(address) now"))

    #expect(runs(MarkdownBlock.parse(item.summary)).compactMap(\.link) == [address], "\(item.summary)")
  }

  /// A definition's `[` after each such character, at the start of the text and in each container.
  @Test(arguments: charactersOutsideASCII.map(\.0), ["", "x\n\n", "> ", "- ", "[^a]: ", "[q]: /u\n"])
  func aCharacterOutsideASCIIBeforeADefinitionHidesNoLink(_ character: Unicode.Scalar, _ container: String) {
    let reason = "\(container)\(character)[r]: smb://h/s\n\n[click][r] [^a]"

    #expect(Reading(MarkdownText.withoutHiddenLinks(reason)).keepsTheLine)
  }

  /// cmark-gfm drops a footnote that nothing cites and an attribute definition (`^[a]:`), so both would hide text.
  @Test(arguments: [
    "[^a]: gone", "[^a[b]: gone", "[^a/[b]:1 gone", "[^https://x/f[a]:1 gone", "> [^a\\]: gone", "^[a]: gone",
    "[^a>[b/[c]: gone", "[^a\\[b/[c]: gone",
  ])
  func aRulesReasonHidesNoTextInADefinition(_ reason: String) {
    #expect(!runs(MarkdownBlock.parse(reason)).contains { $0.text.contains("gone") })

    let summary = Triage.ruleItem(Verdict(state: .waiting, reason: reason)).summary

    #expect(runs(MarkdownBlock.parse(summary)).contains { $0.text.contains("gone") }, "\(summary)")
  }

  /// Beside a reply's ask, a reason too long for the callout's title goes in the callout's body.
  @Test(arguments: names + definingNames)
  func aLongReasonBesideAnAskHidesNoLinkAndShowsAsWritten(_ name: String) {
    let reason = "Fix \(name) on #42; " + String(repeating: "x", count: Triage.ruleTitleLength)

    let callout = Triage.holdCallout(Verdict(state: .needsYou, reason: reason))

    #expect(!hidesALinkOrImage(callout.body), "\(callout.body)")
    #expect(asPlainText(callout.body) == reason)
  }
}
