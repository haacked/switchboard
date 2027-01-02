import Foundation
import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

let reviewHead = "c0ffee"

/// An open thread on PostHog/charts#18303, the PR that `replyTarget` answers.
func reviewThread(
  _ rootId: Int64? = 1001, path: String = "a.swift", line: Int? = 12, outdated: Bool = false, author: String = "ann",
  bot: Bool? = nil, replied: Bool = false, url: String? = nil
) -> MergeDetails.ThreadDetail {
  MergeDetails.ThreadDetail(
    rootId: rootId, url: url ?? "https://github.com/PostHog/charts/pull/18303#discussion_r\(rootId ?? 1)",
    path: path, line: line, outdated: outdated, author: author, bot: bot, excerpt: "Why not use a guard?",
    replied: replied)
}

/// Every thread read and resolved, and no test gaps.
let greenReviewDetails = MergeDetails(threads: 2, threadsRead: 2, openThreads: 0, threadDetails: [])

/// PostHog/charts#18303, approved by stamphog on its head unless `verdicts` says otherwise.
func reviewedPR(
  details: MergeDetails? = greenReviewDetails,
  verdicts: [Review] = [
    Review(author: "stamphog", state: "APPROVED", submittedAt: "2026-11-14T10:00:00Z", commit: reviewHead)
  ],
  reviewRequests: [String]? = [], method: MergeMethod = .merge
) -> PullRequest {
  var pr = PullRequest(
    id: "PR_18303", number: 18303, url: "https://github.com/PostHog/charts/pull/18303", repo: "PostHog/charts",
    title: "Fix the chart", headSha: reviewHead, reviewDecision: .approved, verdicts: verdicts, checks: "SUCCESS",
    reviewRequests: reviewRequests, trunkConfig: method == .trunk, reviewDecisionRead: true,
    mergeQueue: method == .mergeQueue)
  pr.codeOwnerRequests = []
  pr.mergeDetails = details
  return pr
}

/// One review for each way the panel can look, and the rows that it makes amber.
struct PanelShape: Sendable, CustomTestStringConvertible {
  var label: String
  var pr: PullRequest
  var amber: [MergeReview.Row]

  var testDescription: String { label }
}

let panelShapes: [PanelShape] = [
  PanelShape(label: "all green", pr: reviewedPR(), amber: []),
  PanelShape(
    label: "an open thread",
    pr: reviewedPR(
      details: MergeDetails(threads: 1, threadsRead: 1, openThreads: 1, threadDetails: [reviewThread()])),
    amber: [.threads]),
  PanelShape(
    label: "an approval on an earlier commit",
    pr: reviewedPR(verdicts: [Review(author: "stamphog", state: "APPROVED", commit: "0ld")]), amber: [.approval]),
  PanelShape(label: "a pending reviewer", pr: reviewedPR(reviewRequests: ["@carol"]), amber: [.reviewers]),
  PanelShape(
    label: "a test plan gap",
    pr: reviewedPR(details: MergeDetails(testGaps: ["- [ ] Check the e2e suite"], threadDetails: [])),
    amber: [.testPlan]),
  PanelShape(label: "details not read", pr: reviewedPR(details: nil), amber: [.approval, .threads]),
]

/// The shown thread of `detail`, holding drafts `drafts`.
private func shownThread(_ detail: MergeDetails.ThreadDetail = reviewThread(), drafts: [Int] = []) -> MergeReview.Thread
{
  var thread = MergeReview.Thread(detail)
  thread.drafts = drafts
  return thread
}

private func approval(atHead: Bool?, commitsSince: Int? = nil, url: String? = nil) -> MergeReview.Approval {
  MergeReview.Approval(
    author: "stamphog", bot: nil, atHead: atHead, commitsSince: commitsSince, body: nil, url: url, notes: [],
    noteCount: 0)
}

@Suite struct MergeReviewPanelTests {
  // MARK: Which rows show

  @Test(arguments: panelShapes)
  func theFixtureMakesTheRowsItNamesAmber(_ shape: PanelShape) {
    #expect(MergeReview(shape.pr).amber == shape.amber)
  }

  @Test(arguments: panelShapes)
  func theApprovalAndThreadsRowsAlwaysShow(_ shape: PanelShape) {
    let rows = MergeReview(shape.pr).lines.map(\.row)

    #expect(Array(rows.prefix(2)) == [.approval, .threads])
  }

  /// A hidden amber row would leave the merge option demoted with nothing on the card that says why.
  @Test(arguments: panelShapes)
  func everyAmberRowShows(_ shape: PanelShape) {
    let review = MergeReview(shape.pr)

    let shown = Set(review.lines.map(\.row))

    #expect(Set(review.amber).isSubset(of: shown))
  }

  @Test func greenOtherReviewersAndTestPlanRowsAreHidden() {
    let rows = MergeReview(reviewedPR()).lines.map(\.row)

    #expect(rows == [.approval, .threads])
  }

  @Test func anAmberOtherReviewersRowShows() {
    let rows = MergeReview(reviewedPR(reviewRequests: ["@carol"])).lines.map(\.row)

    #expect(rows == [.approval, .threads, .reviewers])
  }

  @Test func anAmberTestPlanRowShows() {
    let pr = reviewedPR(details: MergeDetails(testGaps: ["- [ ] Check the e2e suite"], threadDetails: []))

    #expect(MergeReview(pr).lines.map(\.row) == [.approval, .threads, .testPlan])
  }

  @Test(arguments: [MergeReview.Row.approval, .threads])
  func detailsNotReadSayTheReviewDetailsAreUnread(_ row: MergeReview.Row) throws {
    let review = MergeReview(reviewedPR(details: nil))
    let line = try #require(review.lines.first { $0.row == row })
    let note = row == .approval ? review.approvalNote : review.threadsNote

    #expect(line.amber)
    #expect(note == "sbd hasn't read the review details yet.")
    #expect(line.details.contains(try #require(note)))
  }

  // MARK: Icons

  @Test(arguments: panelShapes)
  func eachRowIsAmberExactlyWhenTheReviewListsIt(_ shape: PanelShape) {
    let review = MergeReview(shape.pr)

    for line in review.lines {
      #expect(line.amber == review.amber.contains(line.row), "\(line.row)")
    }
  }

  @Test func anAmberRowHasTheWarningCalloutsIconAndColor() {
    let icon = MergeReviewPanel.icon(amber: true)

    #expect(icon.name == CalloutView.style(.warning).icon)
    #expect(icon.color == CalloutView.style(.warning).color)
  }

  @Test func aGreenRowHasAGreenCheckmark() {
    let icon = MergeReviewPanel.icon(amber: false)

    #expect(icon.name == "checkmark.circle.fill")
    #expect(icon.color == Hue.green)
  }

  // MARK: Thread place

  @Test func aThreadOnALineShowsItsPathAndLine() {
    #expect(shownThread(reviewThread(path: "a.swift", line: 12)).place == "a.swift:12")
  }

  @Test func aThreadWithoutALineShowsItsPath() {
    #expect(shownThread(reviewThread(path: "a.swift", line: nil)).place == "a.swift")
  }

  @Test(arguments: [Int?.none, 12])
  func anOutdatedThreadSaysOutdatedEvenWithAPath(_ line: Int?) {
    #expect(
      shownThread(reviewThread(path: "a.swift", line: line, outdated: true)).place == "outdated")
  }

  @Test func aThreadWithoutAPathIsOnThePRConversation() {
    #expect(shownThread(reviewThread(path: "", line: nil)).place == "PR conversation")
  }

  // MARK: Author and reply labels

  @Test func aRepliedThreadSaysYouReplied() {
    #expect(shownThread(reviewThread(replied: true)).replyLabel == "you replied")
  }

  @Test func anUnrepliedThreadSaysNoReply() {
    #expect(shownThread(reviewThread(replied: false)).replyLabel == "no reply")
  }

  // MARK: Approval place

  @Test func anApprovalOnTheHeadSaysSo() {
    #expect(approval(atHead: true, commitsSince: 0).place == "on the head")
  }

  @Test(arguments: [(1, "1 commit earlier"), (2, "2 commits earlier"), (14, "14 commits earlier")])
  func anApprovalOnAnEarlierCommitCountsTheCommitsSince(_ since: Int, _ expected: String) {
    #expect(approval(atHead: false, commitsSince: since).place == expected)
  }

  /// sbd lost the commit, for example after a force-push, so the panel can't count.
  @Test func anApprovalOnAnEarlierCommitWithoutACountSaysEarlier() {
    #expect(approval(atHead: false).place == "on an earlier commit")
  }

  @Test func anApprovalOnAnUnknownCommitSaysUnknown() {
    #expect(approval(atHead: nil).place == "on an unknown commit")
  }

  // MARK: Links

  @Test(arguments: [
    "https://github.com/PostHog/charts/pull/18303#discussion_r1001",
    "HTTPS://github.com/PostHog/charts/pull/18303#discussion_r1001",
  ])
  func anHttpsThreadURLIsALink(_ url: String) {
    #expect(MergeReviewPanel.link(url) != nil)
  }

  /// Anyone who can comment on the PR wrote the text around these URLs, and NSWorkspace would run a file or app URL.
  @Test(arguments: [
    "http://github.com/PostHog/charts/pull/18303#discussion_r1001",
    "javascript:alert(1)",
    "file:///etc/passwd",
    "//github.com/PostHog/charts/pull/18303",
    "github.com/PostHog/charts/pull/18303",
    "x-apple-systempreferences:com.apple.preference.security",
    "",
  ])
  func aURLThatIsNotHttpsIsNoLink(_ url: String) {
    #expect(MergeReviewPanel.link(url) == nil)
  }

  @Test func aThreadWhoseURLIsHttpShowsNoLink() {
    let thread = shownThread(reviewThread(url: "http://github.com/PostHog/charts/pull/18303#discussion_r1001"))

    #expect(MergeReviewPanel.link(thread.url) == nil)
  }

  @Test func anApprovalWithoutAURLShowsNoLink() {
    #expect(MergeReviewPanel.link(approval(atHead: true).url) == nil)
  }

  @Test func anApprovalWithAJavascriptURLShowsNoLink() {
    #expect(MergeReviewPanel.link(approval(atHead: true, url: "javascript:alert(1)").url) == nil)
  }

  // MARK: Drafts in a thread

  @Test func aThreadShowsEachDraftItHoldsInOrder() {
    let drafts = [targetedDraft(.ready(replyTarget), number: 1), targetedDraft(.ready(replyTarget), number: 2)]
    let item = TriageItem(title: "Merge", kind: .approval, summary: "", drafts: drafts, source: .session)

    let shown = MergeReviewPanel.drafts(shownThread(drafts: [1, 2]), in: item)

    #expect(shown.map(\.number) == [1, 2])
  }

  @Test func aThreadWithoutDraftsShowsNone() {
    let item = TriageItem(
      title: "Merge", kind: .approval, summary: "", drafts: [targetedDraft(.ready(replyTarget))], source: .session)

    #expect(MergeReviewPanel.drafts(shownThread(), in: item).isEmpty)
  }

  // MARK: Accessibility

  @Test(arguments: panelShapes)
  func eachRowsLabelReadsItsTitle(_ shape: PanelShape) {
    for line in MergeReview(shape.pr).lines {
      #expect(MergeReviewPanel.accessibilityLabel(line).contains(line.title), "\(line.row)")
    }
  }

  /// VoiceOver can't see the icon's color, so the label says whether the row needs a look.
  @Test func anAmberRowAndAGreenRowWithTheSameTitleReadDifferently() {
    let amber = MergeReview.Line(row: .threads, amber: true, title: "Review threads", details: [])
    let green = MergeReview.Line(row: .threads, amber: false, title: "Review threads", details: [])

    #expect(MergeReviewPanel.accessibilityLabel(amber) != MergeReviewPanel.accessibilityLabel(green))
  }
}

// MARK: - Review comment flow (#623)

private let threadsPRURL = "https://github.com/PostHog/charts/pull/18303"

/// The session's call on the thread whose root is `root` on PostHog/charts#18303.
private func reviewCall(_ root: Int64, legit: Bool, reason: String = "It names a real bug.") -> ReviewCall {
  ReviewCall(
    target: ReplyTarget(repo: "PostHog/charts", pr: 18303, kind: .reviewComment, id: root),
    url: "\(threadsPRURL)#discussion_r\(root)", verdict: .init(legit: legit, reason: reason))
}

/// A ready reply target in the thread whose root is `root` on PostHog/charts#18303.
private func threadTarget(_ root: Int64) -> ResolvedTarget {
  ResolvedTarget(
    target: ReplyTarget(repo: "PostHog/charts", pr: 18303, kind: .reviewComment, id: root), root: root, author: "ann",
    path: "a.swift", line: 12, excerpt: "Why not use a guard?", url: "\(threadsPRURL)#discussion_r\(root)")
}

/// The Ready to merge item that sbd's rule gives for PostHog/charts#18303 showing `threads`, with `calls` and a
/// ready draft in each thread whose root `drafted` names. `open` is GitHub's count of open threads.
private func threadsItem(
  _ threads: [MergeDetails.ThreadDetail], calls: [ReviewCall] = [], drafted: [Int64] = [], open: Int? = nil,
  method: MergeMethod = .merge, ref: String = "summary:1"
) -> TriageItem {
  let open = open ?? threads.count
  var pr = reviewedPR(
    details: MergeDetails(threads: open, threadsRead: open, openThreads: open, threadDetails: threads), method: method)
  if method == .unknown { pr.trunkConfig = nil }
  var facts = SessionFacts()
  facts.pr = pr
  var item = Triage.item(facts, Attention.readyToMerge(pr, facts), kind: .work)!
  item.ref = ref
  item.drafts = drafted.enumerated().map {
    targetedDraft(.ready(threadTarget($1)), number: $0 + 1, replyTo: "\(threadsPRURL)#discussion_r\($1)")
  }
  item.review?.attach(drafts: item.drafts, repo: "PostHog/charts", number: 18303)
  item.review?.attach(calls: calls, repo: "PostHog/charts", number: 18303)
  return item
}

/// Three covered threads: 1001 legit, 1002 not legit, and 1003 without a call.
private func threeThreadsItem(drafted: [Int64] = [], extra: [Int64] = []) -> TriageItem {
  threadsItem(
    ([1001, 1002, 1003] + extra).map { reviewThread($0) },
    calls: [reviewCall(1001, legit: true), reviewCall(1002, legit: false)], drafted: drafted)
}

private func coveredIDs(_ item: TriageItem) -> Set<Int64> {
  item.review?.coveredIDs ?? []
}

/// The panel's checkboxes: they start at the legit threads and belong to the item on screen.
@Suite struct MergeReviewPanelThreadPicks {
  @Test func picksStartAtTheLegitThreads() {
    let item = threeThreadsItem()

    #expect(ThreadPicks().on(item).ids == [1001])
  }

  @Test func picksStartAtTheReviewsDefaultPicks() throws {
    let item = threeThreadsItem()

    #expect(ThreadPicks().on(item).ids == (try #require(item.review)).defaultPicks)
  }

  @Test func picksStartEmptyWithoutCalls() {
    let item = threadsItem([reviewThread(1001), reviewThread(1002)])

    #expect(ThreadPicks().on(item).ids.isEmpty)
  }

  @Test func aCheckedThreadStaysCheckedOnTheSameItem() {
    let item = threeThreadsItem()
    var picks = ThreadPicks().on(item)

    picks.toggle(1002)

    #expect(picks.on(item).ids == [1001, 1002])
  }

  @Test func anUncheckedLegitThreadStaysUncheckedOnTheSameItem() {
    let item = threeThreadsItem()
    var picks = ThreadPicks().on(item)

    picks.toggle(1001)

    #expect(picks.on(item).ids.isEmpty)
  }

  /// A thread that takes a draft leaves the covered set without a new ref, because the draft can resolve later.
  @Test func aThreadThatTakesADraftKeepsThePicksOnTheOtherThreads() throws {
    var picks = ThreadPicks().on(threeThreadsItem())
    picks.toggle(1003)
    let drafted = threeThreadsItem(drafted: [1002])
    try #require(coveredIDs(drafted) == [1001, 1003])

    let next = picks.on(drafted)

    #expect(next.ids == [1001, 1003])
  }

  /// A poll can add a thread without a new ref. A legit thread that the user unchecked stays unchecked, and the new
  /// thread starts checked when its call is legit.
  @Test func aNewCoveredThreadKeepsTheUsersPicks() throws {
    var picks = ThreadPicks().on(threeThreadsItem())
    picks.toggle(1001)
    let grown = threadsItem(
      [1001, 1002, 1003, 1004].map { reviewThread($0) },
      calls: [reviewCall(1001, legit: true), reviewCall(1002, legit: false), reviewCall(1004, legit: true)])
    try #require(coveredIDs(grown) == [1001, 1002, 1003, 1004])

    let next = picks.on(grown)

    #expect(next.ids == [1004])
  }

  /// Address sends the picks to sbd. sbd refuses an id that is not covered.
  @Test(arguments: [Int64(9999), 1003])
  func thePicksStayInsideTheCoveredSet(_ id: Int64) {
    let item = threadsItem(
      [reviewThread(1001), reviewThread(1002), reviewThread(1003, replied: true)],
      calls: [reviewCall(1001, legit: true), reviewCall(1003, legit: true)])
    var picks = ThreadPicks().on(item)

    picks.toggle(id)

    #expect(picks.on(item).ids.isSubset(of: coveredIDs(item)))
  }

  /// The call on a replied thread is legit, but the thread is not covered, so it starts unchecked.
  @Test func aRepliedLegitThreadIsNotPicked() {
    let item = threadsItem(
      [reviewThread(1001, replied: true), reviewThread(1002)], calls: [reviewCall(1001, legit: true)])

    #expect(ThreadPicks().on(item).ids.isEmpty)
  }
}

/// The line under the threads that previews what Address does.
@Suite struct MergeReviewPanelAddressPreview {
  @Test func twoOfThreeCheckedFixTwoAndDeclineOne() throws {
    let item = threeThreadsItem()
    var picks = ThreadPicks().on(item)
    picks.toggle(1003)

    #expect(picks.preview(in: try #require(item.review)) == "Fixes 2, drafts a decline for 1")
  }

  @Test func everyThreadCheckedDeclinesNone() throws {
    let item = threeThreadsItem()
    var picks = ThreadPicks().on(item)
    picks.toggle(1002)
    picks.toggle(1003)

    let preview = picks.preview(in: try #require(item.review))

    #expect(preview.contains("Fixes 3"))
    #expect(!preview.contains("decline"))
  }

  @Test func noThreadCheckedFixesNone() throws {
    let item = threeThreadsItem()
    var picks = ThreadPicks().on(item)
    picks.toggle(1001)

    let preview = picks.preview(in: try #require(item.review))

    #expect(preview.contains("decline for 3"))
    #expect(!preview.contains("Fixes"))
  }

  /// A pick that names no covered thread is no fix.
  @Test func aPickOutsideTheCoveredSetIsNotCounted() throws {
    let item = threadsItem([reviewThread(1001), reviewThread(1002)])
    var picks = ThreadPicks().on(item)
    picks.toggle(1001)
    picks.toggle(9999)

    #expect(picks.preview(in: try #require(item.review)) == "Fixes 1, drafts a decline for 1")
  }
}

@Suite struct MergeReviewPanelThreadsSection {
  // MARK: The buttons run the item's options

  @Test(
    arguments: [MergeMethod.merge, .mergeQueue, .trunk, .unknown], [TriageAction.evaluateThreads, .addressThreads])
  func eachButtonRunsTheItemsOptionAtItsIndex(_ method: MergeMethod, _ action: TriageAction) throws {
    let item = threadsItem([reviewThread(1001)], method: method)
    let index = try #require(item.options.firstIndex { $0.action == action })

    #expect(ThreadsSection.optionIndex(action, in: item) == index)
  }

  /// The merge option is absent when sbd can't tell how the repository merges, so the review options move up.
  @Test func withoutAMergeOptionTheButtonsStillFindTheirOptions() throws {
    let item = threadsItem([reviewThread(1001)], method: .unknown)
    try #require(!item.options.contains { $0.action == .merge })

    #expect(ThreadsSection.optionIndex(.evaluateThreads, in: item) == 1)
    #expect(ThreadsSection.optionIndex(.addressThreads, in: item) == 2)
  }

  /// sbd refuses Address when a covered thread is missing from `seen`, so a thread that a poll added after the panel
  /// drew gets no decline draft that the user never saw.
  @Test func addressPassesTheCheckedThreadsAndTheCoveredThreadsThatThePanelShows() throws {
    let item = threadsItem(
      [reviewThread(1001), reviewThread(1002), reviewThread(1003), reviewThread(1004, replied: true)],
      calls: [reviewCall(1001, legit: true)])
    var picks = ThreadPicks().on(item)
    picks.toggle(1003)
    let index = try #require(ThreadsSection.optionIndex(.addressThreads, in: item))

    let choice = ThreadsSection.choice(index, in: item, review: try #require(item.review), picks: picks)

    #expect(
      choice
        == ThreadsSection.Choice(
          number: index + 1, action: .addressThreads, label: "Address review comments", threads: [1001, 1003],
          seen: [1001, 1002, 1003]))
  }

  /// An empty pick is the user's choice to fix nothing, which differs from a missing one.
  @Test func addressPassesAnEmptyPickWhenEveryThreadIsUnchecked() throws {
    let item = threadsItem([reviewThread(1001)], calls: [reviewCall(1001, legit: true)])
    var picks = ThreadPicks().on(item)
    picks.toggle(1001)
    let index = try #require(ThreadsSection.optionIndex(.addressThreads, in: item))

    let choice = ThreadsSection.choice(index, in: item, review: try #require(item.review), picks: picks)

    #expect(choice.threads == [])
    #expect(choice.seen == [1001])
  }

  @Test func evaluatePassesNeitherThreadsNorTheShownThreads() throws {
    let item = threeThreadsItem()
    let index = try #require(ThreadsSection.optionIndex(.evaluateThreads, in: item))

    let choice = ThreadsSection.choice(
      index, in: item, review: try #require(item.review), picks: ThreadPicks().on(item))

    #expect(
      choice
        == ThreadsSection.Choice(
          number: index + 1, action: .evaluateThreads, label: "Evaluate review comments", threads: nil, seen: nil))
  }

  @Test(arguments: [TriageAction.evaluateThreads, .addressThreads])
  func anItemWithoutCoveredThreadsShowsNoButton(_ action: TriageAction) {
    let item = threadsItem([reviewThread(1001, replied: true)])

    #expect(ThreadsSection.optionIndex(action, in: item) == nil)
  }

  // MARK: Badges

  @Test func aLegitCallShowsALegitBadge() {
    #expect(ThreadsSection.badgeText(ReviewCall.Verdict(legit: true, reason: "A real bug.")) == "Legit")
  }

  @Test func aNotLegitCallShowsANotLegitBadge() {
    #expect(ThreadsSection.badgeText(ReviewCall.Verdict(legit: false, reason: "Style only.")) == "Not legit")
  }

  @Test func aThreadWithoutACallShowsNoBadge() {
    #expect(ThreadsSection.badgeText(nil) == nil)
  }

  // MARK: VoiceOver

  private func thread(call: ReviewCall.Verdict?) -> MergeReview.Thread {
    var thread = MergeReview.Thread(reviewThread(1001, path: "a.swift", line: 12, author: "ann"))
    thread.call = call
    return thread
  }

  @Test(arguments: [nil, ReviewCall.Verdict(legit: true, reason: "A real bug.")])
  func aCheckboxNamesTheThreadsPlaceAndAuthor(_ call: ReviewCall.Verdict?) {
    let label = ThreadsSection.checkboxLabel(thread(call: call))

    #expect(label.contains("a.swift:12"))
    #expect(label.contains("ann"))
  }

  @Test func aLegitCheckboxSaysLegit() {
    let label = ThreadsSection.checkboxLabel(thread(call: .init(legit: true, reason: "A real bug."))).lowercased()

    #expect(label.contains("legit"))
    #expect(!label.contains("not legit"))
  }

  @Test func aNotLegitCheckboxSaysNotLegit() {
    let label = ThreadsSection.checkboxLabel(thread(call: .init(legit: false, reason: "Style only."))).lowercased()

    #expect(label.contains("not legit"))
  }

  /// VoiceOver can't see the badge's text, so two threads that differ only in their call read differently.
  @Test func twoCallsOnTheSameThreadReadDifferently() {
    let legit = ThreadsSection.checkboxLabel(thread(call: .init(legit: true, reason: "Same.")))
    let notLegit = ThreadsSection.checkboxLabel(thread(call: .init(legit: false, reason: "Same.")))

    #expect(legit != notLegit)
  }

  @Test func aCheckboxWithoutACallSaysNoCall() {
    let label = ThreadsSection.checkboxLabel(thread(call: nil)).lowercased()

    #expect(!label.contains("legit"))
  }

  // MARK: The row's start

  /// A thread that the user replied to is not covered, so the row has no checkbox or button to show.
  @Test func aRowWithoutCoveredThreadsCallsOrDraftsStartsClosed() throws {
    let review = try #require(threadsItem([reviewThread(1001, replied: true)]).review)
    try #require(review.covered.isEmpty)

    #expect(!MergeReviewPanel.startsOpen(review, held: []))
  }

  /// The Action section leaves Evaluate and Address to the row, so a covered thread opens it to show them.
  @Test func aRowWithACoveredThreadStartsOpen() throws {
    let review = try #require(threadsItem([reviewThread(1001)]).review)
    try #require(!review.covered.isEmpty)

    #expect(MergeReviewPanel.startsOpen(review, held: []))
  }

  @Test func aRowWithADraftStartsOpen() throws {
    let item = threadsItem([reviewThread(1001)], drafted: [1001])
    let review = try #require(item.review)
    try #require(review.covered.isEmpty)

    #expect(MergeReviewPanel.startsOpen(review, held: Set(review.draftNumbers)))
  }

  /// A replied thread is not covered, so only its call opens the row.
  @Test(arguments: [true, false])
  func aRowWithACallStartsOpen(_ legit: Bool) throws {
    let item = threadsItem(
      [reviewThread(1001, replied: true), reviewThread(1002, replied: true)], calls: [reviewCall(1002, legit: legit)])
    let review = try #require(item.review)
    try #require(review.covered.isEmpty)

    #expect(MergeReviewPanel.startsOpen(review, held: []))
  }

  /// A call on a thread that the panel doesn't show attaches nowhere, so there is nothing to show.
  @Test func aCallOnAnUnshownThreadLeavesTheRowClosed() throws {
    let item = threadsItem([reviewThread(1001, replied: true)], calls: [reviewCall(4242, legit: true)])

    #expect(!MergeReviewPanel.startsOpen(try #require(item.review), held: []))
  }

  // MARK: The row on the same ref

  /// A rule item keeps its ref when a poll adds a thread at the same head, so only the change opens the row.
  @Test func aThreadThatAPollAddsOpensTheRow() {
    #expect(MergeReviewPanel.opensThreads(coveredIDs(threeThreadsItem()), coveredIDs(threeThreadsItem(extra: [1004]))))
  }

  @Test func aThreadThatLosesItsDraftOpensTheRow() throws {
    let drafted = coveredIDs(threeThreadsItem(drafted: [1002]))
    try #require(drafted == [1001, 1003])

    #expect(MergeReviewPanel.opensThreads(drafted, coveredIDs(threeThreadsItem())))
  }

  /// The row closes only when the user closes it, so it stays as it is when a thread leaves the covered set.
  @Test func aThreadThatTakesADraftLeavesTheRowAsItIs() {
    #expect(
      !MergeReviewPanel.opensThreads(coveredIDs(threeThreadsItem()), coveredIDs(threeThreadsItem(drafted: [1002]))))
  }

  @Test func theSameCoveredThreadsLeaveTheRowAsItIs() {
    #expect(!MergeReviewPanel.opensThreads(coveredIDs(threeThreadsItem()), coveredIDs(threeThreadsItem())))
  }

  @Test func aCoveredSetSwapOpensTheRow() {
    let first = coveredIDs(threadsItem([reviewThread(1001)]))
    let next = coveredIDs(threadsItem([reviewThread(1002)]))

    #expect(MergeReviewPanel.opensThreads(first, next))
  }

  @Test func aNewDraftOpensTheRowAndARemovedDraftDoesNot() {
    #expect(MergeReviewPanel.opensThreads([1], [1, 2]))
    #expect(!MergeReviewPanel.opensThreads([1, 2], [1]))
  }

  // MARK: Threads the panel doesn't show

  /// The flow covers only the shown threads, so the panel says when the PR has more.
  @Test func moreOpenThreadsThanShownAddANote() throws {
    let shown = (1...MergeDetails.maxThreadDetails).map { reviewThread(Int64(1000 + $0)) }
    let review = try #require(threadsItem(shown, open: shown.count + 2).review)
    try #require(review.moreOpen)

    #expect(review.threadsNote != nil)
  }

  @Test func everyOpenThreadShownAddsNoNote() throws {
    let review = try #require(threadsItem([reviewThread(1001), reviewThread(1002)]).review)
    try #require(!review.moreOpen)

    #expect(review.threadsNote == nil)
  }
}

/// The two buttons click the item's options through `BoardModel.choose`. sbd builds the text, so the app sends only
/// which threads to fix.
@MainActor
@Suite struct MergeReviewPanelChoose {
  @Test func addressSendsTheCheckedThreadsAsStrings() async throws {
    let sent = await firstRequest {
      $0.choose("s1", ref: "summary:1", option: 4, action: .addressThreads, threads: [1002, 1001])
    }

    #expect(sent.op == "choose")
    let threads = try #require(sent.args["threads"]?.array)
    #expect(Set(threads.compactMap(\.string)) == ["1001", "1002"])
    #expect(threads.count == 2)
  }

  @Test func addressSendsTheItemsRefOptionAndAction() async {
    let sent = await firstRequest {
      $0.choose("s1", ref: "summary:1", option: 4, action: .addressThreads, threads: [1001])
    }

    #expect(sent.args["session"] == "s1")
    #expect(sent.args["ref"] == "summary:1")
    #expect(sent.args["option"] == "4")
    #expect(sent.args["action"] == "addressThreads")
  }

  /// sbd fixes the legit threads when `threads` is missing, so an empty pick must still send the key.
  @Test func addressWithNothingCheckedSendsAnEmptyList() async {
    let sent = await firstRequest {
      $0.choose("s1", ref: "summary:1", option: 4, action: .addressThreads, threads: [])
    }

    #expect(sent.args["threads"] == .array([]))
  }

  /// The session reads the threads with gh. A text from the app would reach it as the user's words.
  @Test func addressSendsNoText() async {
    let sent = await firstRequest {
      $0.choose("s1", ref: "summary:1", option: 4, action: .addressThreads, threads: [1001])
    }

    #expect(Set(sent.args.keys) == ["session", "option", "ref", "action", "threads"])
  }

  @Test func evaluateSendsNoThreads() async {
    let sent = await firstRequest {
      $0.choose("s1", ref: "summary:1", option: 3, action: .evaluateThreads)
    }

    #expect(sent.args == ["session": "s1", "option": "3", "ref": "summary:1", "action": "evaluateThreads"])
  }
}
