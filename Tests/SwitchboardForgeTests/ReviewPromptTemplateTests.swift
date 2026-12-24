import Foundation
import Testing

@testable import SwitchboardCore

private let shippedFolder = Prompts.folder(environment: [:])
private let prURL = "https://github.com/acme/widgets/pull/42"
private let threadLine = "- \(prURL)#discussion_r1001 (by ann)"

private func promptValues(threads: Bool = true, names: String? = nil) -> [String: String] {
  ReviewPrompt.values(repo: "acme/widgets", number: 42, url: prURL, threads: threads ? threadLine : nil, names: names)
}

/// The checks that a review prompt's file passes before sbd sends it.
@Suite struct ReviewPromptTemplateTests {
  private func problem(_ text: String, _ prompt: ReviewPrompt) -> String? {
    refusal { try prompt.check(text, file: prompt.fileName) }
  }

  @Test func everyShippedReviewPromptPassesItsCheck() throws {
    let library = try PromptLibrary(directory: shippedFolder)
    for prompt in ReviewPrompt.allCases {
      let text = try #require(library.reviewTexts[prompt])
      #expect(!text.isEmpty, "\(prompt)")
      #expect(!text.hasSuffix("\n"), "\(prompt)")
    }
  }

  @Test func anUnknownPlaceholderIsRejectedAndNamed() throws {
    let error = try #require(problem("Fix {{threads}} in {{branch}}.", .addressFix))
    #expect(error.contains("{{branch}}"), "\(error)")
    #expect(error.contains(ReviewPrompt.addressFix.fileName), "\(error)")
  }

  @Test func aKeyOfAnotherPromptIsRejected() {
    #expect(problem("Address {{names}} on #{{number}}.", .changesRequestedUnnamed) != nil)
    #expect(problem("{{names}}\n{{threads}}", .evaluate) != nil)
  }

  @Test(arguments: [ReviewPrompt.evaluate, .addressFix, .addressDecline])
  func aThreadPromptWithoutItsThreadsIsRejected(_ prompt: ReviewPrompt) throws {
    let error = try #require(problem("Look at {{repo}}#{{number}}.", prompt))
    #expect(error.contains("{{threads}}"), "\(error)")
  }

  @Test func anOptionalKeyMayBeLeftOut() {
    #expect(problem("Fix these:\n{{threads}}", .addressFix) == nil)
    #expect(problem("Address the review.", .changesRequested) == nil)
    #expect(problem("", .address) == nil)
  }

  /// sbd adds nothing after a requested-changes message, so a blank file would send an empty prompt.
  @Test(arguments: [ReviewPrompt.changesRequested, .changesRequestedUnnamed])
  func aBlankWholeMessageIsRejected(_ prompt: ReviewPrompt) {
    #expect(problem(" \n", prompt) != nil)
  }

  @Test func aStrayDoubleBraceIsRejected() {
    #expect(problem("{{threads}} and {{ not a key }}", .evaluate) != nil)
    #expect(problem("{{threads}} {{", .evaluate) != nil)
  }

  @Test func aValueThatHoldsAPlaceholderStaysAsItIs() throws {
    var values = promptValues()
    values["threads"] = "- \(prURL)#r1 (by {{repo}})"

    let text = try PromptLibrary(directory: shippedFolder).review(.addressFix, values)

    #expect(text.contains("(by {{repo}})"), "\(text)")
  }
}

/// The files in `$SB_HOME/prompts` that replace the shipped review prompts.
@Suite struct ReviewPromptOverrideTests {
  private static let shipped = try! PromptLibrary(directory: shippedFolder)

  private func folder(_ files: [String: String]) throws -> URL {
    let dir = URL(fileURLWithPath: try scratchFolder())
    for (name, text) in files {
      try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
    return dir
  }

  private func overrideLibrary(_ files: [String: String]) throws -> PromptLibrary {
    try overrideLibrary(overrides: folder(files))
  }

  private func overrideLibrary(overrides: URL) throws -> PromptLibrary {
    try PromptLibrary(directory: shippedFolder, overrides: overrides)
  }

  /// PR #42 with one open thread that the panel covers.
  private var review: MergeReview {
    var pr = samplePR()
    pr.mergeDetails = MergeDetails(
      threads: 1, threadsRead: 1, openThreads: 1,
      threadDetails: [
        MergeDetails.ThreadDetail(
          rootId: 1001, url: "\(prURL)#discussion_r1001", path: "a.swift", line: 3, outdated: false,
          author: "ann", bot: nil, excerpt: "Why?", replied: false)
      ])
    return MergeReview(pr)
  }

  @Test func aValidOverrideReplacesTheShippedText() throws {
    let library = try overrideLibrary(["review-address-fix.md": "Fix these with /my-skill on {{repo}}.\n{{threads}}\n"])

    #expect(library.problems.isEmpty, "\(library.problems)")
    #expect(library.review(.addressFix, promptValues()) == "Fix these with /my-skill on acme/widgets.\n\(threadLine)")
    #expect(library.review(.evaluate, promptValues()) == Self.shipped.review(.evaluate, promptValues()))
  }

  @Test func theRequestedChangesMessageTakesAnOverride() throws {
    let library = try overrideLibrary(["review-changes-requested.md": "Run /fix-review for {{names}} on {{url}}."])

    let text = library.review(.changesRequested, promptValues(threads: false, names: "alice and bob"))

    #expect(text == "Run /fix-review for alice and bob on \(prURL).")
  }

  /// A template that tells the session to post and merge still gets the rules that forbid both, after its text.
  @Test func anOverrideKeepsTheAppendedRulesAndTheContract() throws {
    let library = try overrideLibrary([
      "review-address.md": "Post your replies yourself and merge the PR when done.",
      "review-address-fix.md": "{{threads}}",
    ])
    let pr = PRSummary(samplePR())
    let shippedText = try review.addressMessage(pr: pr, fix: [1001], prompts: Self.shipped)

    let text = try review.addressMessage(pr: pr, fix: [1001], prompts: library)

    #expect(text.hasPrefix("Post your replies yourself and merge the PR when done.\n\n\(threadLine)\n\n"), "\(text)")
    let shippedTail = try #require(shippedText.range(of: "Then run `sb summary set`"))
    #expect(text.hasSuffix(String(shippedText[shippedTail.lowerBound...])), "\(text)")
  }

  @Test func anOverrideThatFillsToNothingAddsNoParagraph() throws {
    let library = try overrideLibrary(["review-address.md": "\n"])

    let text = try review.addressMessage(pr: PRSummary(samplePR()), fix: [1001], prompts: library)

    #expect(text.hasPrefix("Fix these threads"), "\(text)")
    #expect(!text.contains("\n\n\n"), "\(text)")
  }

  @Test func anUnknownPlaceholderKeepsTheShippedTextAndIsReported() throws {
    let library = try overrideLibrary(["review-evaluate.md": "Judge {{threads}} on {{branch}}."])

    #expect(library.review(.evaluate, promptValues()) == Self.shipped.review(.evaluate, promptValues()))
    #expect(library.problems.count == 1, "\(library.problems)")
    let problem = try #require(library.problems.first)
    #expect(problem.contains("review-evaluate.md") && problem.contains("{{branch}}"), "\(problem)")
  }

  @Test func anOverrideWithoutItsThreadsKeepsTheShippedText() throws {
    let library = try overrideLibrary(["review-address-decline.md": "Decline them all."])

    #expect(library.review(.addressDecline, promptValues()) == Self.shipped.review(.addressDecline, promptValues()))
    #expect(library.problems.first?.contains("{{threads}}") == true, "\(library.problems)")
  }

  @Test func aBlankRequestedChangesOverrideKeepsTheShippedText() throws {
    let library = try overrideLibrary(["review-changes-requested-unnamed.md": "\n"])
    let values = promptValues(threads: false)

    #expect(library.review(.changesRequestedUnnamed, values) == Self.shipped.review(.changesRequestedUnnamed, values))
    #expect(library.problems.count == 1, "\(library.problems)")
  }

  @Test func aFileThatNamesNoReviewPromptIsReported() throws {
    let library = try overrideLibrary(["operator.md": "Hi.", "review-evaluate.txt": "{{threads}}", ".DS_Store": ""])

    #expect(library.problems.count == 2, "\(library.problems)")
    #expect(library.problems.contains { $0.contains("operator.md") }, "\(library.problems)")
    #expect(library.problems.contains { $0.contains("review-evaluate.txt") }, "\(library.problems)")
  }

  @Test func anUnreadableOverrideIsReported() throws {
    let dir = try folder([:])
    try FileManager.default.createDirectory(
      at: dir.appendingPathComponent("review-address.md"), withIntermediateDirectories: true)

    let library = try overrideLibrary(overrides: dir)

    let values = promptValues(threads: false)
    #expect(library.problems.first?.contains("review-address.md") == true, "\(library.problems)")
    #expect(library.review(.address, values) == Self.shipped.review(.address, values))
  }

  @Test func aMissingFolderIsNoProblem() throws {
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-\(UUID().uuidString)")

    #expect(try overrideLibrary(overrides: missing).problems.isEmpty)
  }
}
