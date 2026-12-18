import Foundation
import Testing

@testable import SwitchboardCore

/// The exact text of the review prompts that sbd sends with the bundled templates. Each test spells out the whole
/// message, so a change to a template or to the text that code adds shows up here.
@Suite struct ReviewPromptTextTests {
  private static let pr = PRSummary(
    {
      var pr = samplePR()
      pr.mergeDetails = MergeDetails(threads: 2, threadsRead: 2, openThreads: 2, threadDetails: [])
      return pr
    }())
  private static let firstURL = "https://github.com/Acme/Widgets/pull/42/files#discussion_r1001"
  private static let secondURL = "https://github.com/acme/widgets/pull/42#r1002"
  private static let firstLine = "- \(firstURL) (by ann)"
  private static let secondLine = "- \(secondURL) (by greptile-apps (bot))"

  private static let evaluateIntro =
    "Evaluate the open review threads on acme/widgets#42 (https://github.com/acme/widgets/pull/42). Read each "
    + "thread below with `gh api`, and read the code that it points at. Change nothing."
  private static let evaluateContract =
    "Then run `sb summary set` with a \"reviewCalls\" entry for each thread above: "
    + "{\"thread\": \"<the thread's URL as given here>\", \"legit\": true or false, \"reason\": \"<one line>\"}. "
    + "\"legit\" is true when the comment names a real problem that the PR should fix. "
    + "`sb summary help` describes the format."
  private static let addressIntro =
    "Address the open review threads on acme/widgets#42 (https://github.com/acme/widgets/pull/42). Read each "
    + "thread below with `gh api`."
  private static let fixHeading = "Fix these threads: change the code, test it, commit, and push."
  private static let declineHeading = "Change no code for these threads, and draft a reply that says why not."
  private static let addressContract =
    "Then run `sb summary set` with one entry in \"drafts\" for each thread above, with \"replyTo\" set to the "
    + "thread's URL exactly as given here. A reply to a fixed thread says what changed and names the commit. "
    + "A reply to another thread says why the code stays as it is. Give the same \"reviewCalls\" again, one per "
    + "thread, because the new card replaces the one that held them."
  private static let rules = [
    "Don't post replies, don't resolve threads, and don't run address-pr-reviews or any other skill that posts "
      + "or resolves. The user posts each reply from the Inbox. A resolved thread leaves the panel, so its draft "
      + "would have no thread to attach to.",
    "Don't merge the PR.",
    "End your turn after `sb summary set`, and don't set a wait. A wait resumes you with a new prompt, which "
      + "drops your card before the user sees it.",
  ]
  private static let moreOpen =
    "The PR has more open review threads than the Inbox shows. Leave the others alone in this round."
  private static let unread =
    "sbd hasn't read all of the PR's review threads, so the PR may have open threads that the Inbox "
    + "doesn't show. Leave them alone in this round."

  private static func thread(_ id: Int64, url: String, author: String, bot: Bool? = nil)
    -> MergeDetails.ThreadDetail
  {
    MergeDetails.ThreadDetail(
      rootId: id, url: url, path: "a.swift", line: 3, outdated: false, author: author, bot: bot,
      excerpt: "Why not use a guard?", replied: false)
  }

  private static func review(open: Int? = nil, total: Int? = nil, read: Int? = nil, onlyFirst: Bool = false)
    -> MergeReview
  {
    var threads = [thread(1001, url: firstURL, author: "ann")]
    if !onlyFirst { threads.append(thread(1002, url: secondURL, author: "greptile-apps", bot: true)) }
    var pr = samplePR()
    let open = open ?? threads.count
    let total = total ?? open
    pr.mergeDetails = MergeDetails(
      threads: total, threadsRead: read ?? total, openThreads: open, threadDetails: threads)
    return MergeReview(pr)
  }

  private static func paragraphs(_ parts: [String]) -> String { (parts + rules).joined(separator: "\n\n") }

  @Test func evaluate() {
    let expected = Self.paragraphs([
      Self.evaluateIntro, "\(Self.firstLine)\n\(Self.secondLine)", Self.evaluateContract,
    ])

    #expect(Self.review().evaluateMessage(pr: Self.pr) == expected)
  }

  @Test func evaluateWithMoreOpenThreads() {
    let expected = Self.paragraphs([
      Self.evaluateIntro, "\(Self.firstLine)\n\(Self.secondLine)", Self.moreOpen, Self.evaluateContract,
    ])

    #expect(Self.review(open: 12).evaluateMessage(pr: Self.pr) == expected)
  }

  @Test func evaluateWithAPartialRead() {
    let expected = Self.paragraphs([Self.evaluateIntro, Self.firstLine, Self.unread, Self.evaluateContract])

    #expect(Self.review(open: 1, total: 150, read: 100, onlyFirst: true).evaluateMessage(pr: Self.pr) == expected)
  }

  @Test func addressFixingEveryThread() throws {
    let expected = Self.paragraphs([
      Self.addressIntro, "\(Self.fixHeading)\n\(Self.firstLine)\n\(Self.secondLine)", Self.addressContract,
    ])

    #expect(try Self.review().addressMessage(pr: Self.pr, fix: [1001, 1002]) == expected)
  }

  @Test func addressDecliningEveryThread() throws {
    let expected = Self.paragraphs([
      Self.addressIntro, "\(Self.declineHeading)\n\(Self.firstLine)\n\(Self.secondLine)", Self.addressContract,
    ])

    #expect(try Self.review().addressMessage(pr: Self.pr, fix: []) == expected)
  }

  @Test func addressFixingOneAndDecliningTheOther() throws {
    let expected = Self.paragraphs([
      Self.addressIntro, "\(Self.fixHeading)\n\(Self.secondLine)", "\(Self.declineHeading)\n\(Self.firstLine)",
      Self.addressContract,
    ])

    #expect(try Self.review().addressMessage(pr: Self.pr, fix: [1002]) == expected)
  }

  @Test func addressWithMoreOpenThreads() throws {
    let expected = Self.paragraphs([
      Self.addressIntro, "\(Self.fixHeading)\n\(Self.firstLine)", "\(Self.declineHeading)\n\(Self.secondLine)",
      Self.moreOpen, Self.addressContract,
    ])

    #expect(try Self.review(open: 12).addressMessage(pr: Self.pr, fix: [1001]) == expected)
  }

  @Test(arguments: [
    (["alice"], "Address the changes that alice requested on #42."),
    (["alice", "bob"], "Address the changes that alice and bob requested on #42."),
  ])
  func changesRequestedByName(_ names: [String], _ expected: String) throws {
    let pr = samplePR(verdicts: names.map { sampleVerdict($0, "CHANGES_REQUESTED", on: samplePRHead) })

    let option = try #require(Attention.openPR(try prFacts(pr))?.options.first)

    #expect(option.label == "Address the review")
    #expect(option.message == expected)
  }

  @Test func changesRequestedWithoutAName() throws {
    let option = try #require(
      Attention.openPR(try prFacts(samplePR(reviewDecision: .changesRequested)))?.options.first)

    #expect(option.label == "Address the review")
    #expect(option.message == "Address the requested changes on #42.")
  }
}
