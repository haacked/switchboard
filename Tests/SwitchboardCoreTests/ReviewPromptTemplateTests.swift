import Foundation
import Testing

@testable import SwitchboardCore

/// The checks that a review prompt's file passes before sbd sends it.
@Suite struct ReviewPromptTemplateTests {
  private func check(_ text: String, _ prompt: ReviewPrompt) throws {
    try PromptTemplate.check(text, keys: prompt.keys, required: prompt.required, file: prompt.fileName)
  }

  private func problem(_ text: String, _ prompt: ReviewPrompt) -> String? {
    do {
      try check(text, prompt)
      return nil
    } catch { return "\(error)" }
  }

  @Test func everyShippedReviewPromptPassesItsCheck() throws {
    let library = try PromptLibrary(directory: Prompts.folder(environment: [:]))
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

  @Test func anOptionalKeyMayBeLeftOut() throws {
    try check("Fix these:\n{{threads}}", .addressFix)
    try check("Address the review.", .changesRequested)
    try check("", .address)
  }

  @Test func aStrayDoubleBraceIsRejected() {
    #expect(problem("{{threads}} and {{ not a key }}", .evaluate) != nil)
    #expect(problem("{{threads}} {{", .evaluate) != nil)
  }

  @Test func aValueThatHoldsAPlaceholderStaysAsItIs() throws {
    let library = try PromptLibrary(directory: Prompts.folder(environment: [:]))
    let values = ReviewPrompt.values(repo: "acme/widgets", number: 42, url: "https://github.com/acme/widgets/pull/42")
      .merging([
        "threads": "- https://github.com/acme/widgets/pull/42#r1 (by {{repo}})"
      ]) { $1 }

    let text = library.review(.addressFix, values)

    #expect(text.contains("(by {{repo}})"), "\(text)")
  }
}
