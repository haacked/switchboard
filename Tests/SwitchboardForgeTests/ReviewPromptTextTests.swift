import Foundation
import Testing

@testable import SwitchboardCore

/// The exact text of the requested-changes options with the shipped templates. `MergeReviewTests.ExactText` pins
/// the review thread messages.
@Suite struct ReviewPromptTextTests {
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
