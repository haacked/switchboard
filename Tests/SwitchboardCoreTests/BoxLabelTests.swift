import Foundation
import Testing

@testable import SwitchboardCore

/// A branch, the workspace owner, the region, and the label that hogli's `derive_label` gives them.
struct LabelCase: CustomTestStringConvertible, Sendable {
  var branch: String
  var owner: String
  var region: String
  var label: String

  init(_ branch: String, owner: String, region: String, label: String) {
    self.branch = branch
    self.owner = owner
    self.region = region
    self.label = label
  }

  var testDescription: String { "\(branch) for \(owner) in \(region)" }
}

private let us = "us-east-1"
private let eu = "eu-central-1"

/// An owner whose name leaves a us-east-1 label budget of exactly 4.
private let ownerWithBudget4 = "abcdefghijklmnopqrst"

/// The labels that hogli's `derive_label(branch, label_budget(owner, region), owner)` returned for each case, from
/// hogli's worktree.py on 2026-12-04. Copy new rows from hogli's Python, never from BoxLabel.
private let hogliLabels: [LabelCase] = [
  LabelCase("feat-x", owner: "tester", region: us, label: "feat-x"),
  LabelCase("tester/feat-x", owner: "tester", region: us, label: "feat-x"),
  LabelCase("Tester/Feat-X", owner: "tester", region: us, label: "feat-x"),
  LabelCase("worktree-feat", owner: "tester", region: us, label: "feat"),
  LabelCase("worktree/feat", owner: "tester", region: us, label: "feat"),
  LabelCase("worktree-tester/x", owner: "tester", region: us, label: "x"),
  LabelCase("tester/worktree-x", owner: "tester", region: us, label: "worktree-x"),
  LabelCase("worktree-", owner: "tester", region: us, label: "worktree"),
  LabelCase("tester/", owner: "tester", region: us, label: "tester"),
  LabelCase("///", owner: "tester", region: us, label: "732c"),
  LabelCase("feat/ünïcode", owner: "tester", region: us, label: "feat-n-code"),
  LabelCase("Feature_Branch..Name", owner: "tester", region: us, label: "feature-branc-92d9"),
  LabelCase("--lead--", owner: "tester", region: us, label: "lead"),
  LabelCase("abcdefghijklmnopqr", owner: "tester", region: us, label: "abcdefghijklmnopqr"),
  LabelCase("abcdefghijklmnopqrs", owner: "tester", region: us, label: "abcdefghijklm-e250"),
  LabelCase("abcdefghijklmno", owner: "tester", region: eu, label: "abcdefghijklmno"),
  LabelCase("abcdefghijklmnop", owner: "tester", region: eu, label: "abcdefghij-f39d"),
  LabelCase("abcdefghijklmnop", owner: "tester", region: us, label: "abcdefghijklmnop"),
  LabelCase("eu", owner: "tester", region: us, label: "eu-4d02"),
  LabelCase("x-eu", owner: "tester", region: us, label: "x-eu-e7c0"),
  LabelCase("eu", owner: "tester", region: eu, label: "eu-4d02"),
  LabelCase("x-eu", owner: "tester", region: eu, label: "x-eu-e7c0"),
  LabelCase("feat-eu-2", owner: "tester", region: us, label: "feat-eu-2"),
  LabelCase("abcdefghijkl-mnopqrst", owner: "tester", region: us, label: "abcdefghijkl-d3aa"),
  LabelCase("phil-h/login-page", owner: "phil-h", region: us, label: "login-page"),
  LabelCase("other/feat", owner: "tester", region: us, label: "other-feat"),
  LabelCase("a-long-branch-name", owner: "abcdefghijklmnopqrst", region: us, label: "1743"),
  LabelCase("ab", owner: "abcdefghijklmnopqrst", region: us, label: "ab"),
  LabelCase("a-long-branch", owner: "abcdefghijklmnopq", region: eu, label: "6439"),
  LabelCase("haacked/170-devbox-host", owner: "haacked", region: us, label: "170-devbox-host"),
  LabelCase("haacked/cdp-dlq-breaker-counts-lookups", owner: "haacked", region: us, label: "cdp-dlq-brea-f375"),
  LabelCase("haacked/cdp-dlq-breaker-counts-lookups", owner: "haacked", region: eu, label: "cdp-dlq-b-f375"),
  LabelCase("x", owner: "abcdefghijklmnopq", region: eu, label: "x"),
]

@Suite struct BoxLabelTests {
  private func label(_ branch: String, owner: String = "tester", region: String = us) throws -> String {
    try BoxLabel.derive(branch: branch, owner: owner, region: region)
  }

  @Test func dropsTheOwnersPrefix() throws {
    #expect(try label("tester/feat-x") == "feat-x")
  }

  @Test func dropsTheOwnersPrefixInAnyCase() throws {
    #expect(try label("Tester/Feat-X") == "feat-x")
  }

  @Test func keepsAnotherOwnersPrefixAsPartOfTheLabel() throws {
    #expect(try label("other/feat") == "other-feat")
  }

  @Test(arguments: ["worktree-feat", "worktree/feat"])
  func dropsTheWorktreePrefix(branch: String) throws {
    #expect(try label(branch) == "feat")
  }

  /// hogli drops the prefixes in one pass in a fixed order: worktree-, worktree/, then the owner's.
  @Test func dropsTheWorktreePrefixBeforeTheOwnersOnly() throws {
    #expect(try label("worktree-tester/x") == "x")
    #expect(try label("tester/worktree-x") == "worktree-x")
  }

  @Test func keepsABranchThatIsOnlyAPrefix() throws {
    #expect(try label("worktree-") == "worktree")
    #expect(try label("tester/") == "tester")
  }

  @Test func lowercasesAndReplacesEachRunOfOtherCharactersWithOneDash() throws {
    #expect(try label("--Lead__And..Trail--") == "lead-and-trail")
  }

  @Test func replacesLettersOutsideASCII() throws {
    #expect(try label("feat/\u{FC}n\u{EF}code") == "feat-n-code")
  }

  @Test func keepsALabelThatFillsTheBudget() throws {
    #expect(try label("abcdefghijklmnopqr") == "abcdefghijklmnopqr")
  }

  @Test func addsTheHashWhenCut() throws {
    let cut = try label("abcdefghijklmnopqrs")

    #expect(cut == "abcdefghijklm-e250")
    #expect(cut.count == 18)
  }

  @Test func dropsADashThatTheCutLeavesAtTheEnd() throws {
    #expect(try label("abcdefghijkl-mnopqrst") == "abcdefghijkl-d3aa")
  }

  @Test func twoLongBranchesWithOnePrefixGetTwoLabels() throws {
    #expect(try label("abcdefghijklmnopqrs-one") != label("abcdefghijklmnopqrs-two"))
  }

  @Test func aBranchWithNoLetterOrDigitIsTheHashAlone() throws {
    #expect(try label("///") == "732c")
  }

  /// A label of `eu` or one that ends in `-eu` would read as the region, so it gets the hash.
  @Test(arguments: [us, eu])
  func addsTheHashForEuAndXEu(region: String) throws {
    #expect(try label("eu", region: region) == "eu-4d02")
    #expect(try label("x-eu", region: region) == "x-eu-e7c0")
  }

  @Test func keepsEuInsideTheLabel() throws {
    #expect(try label("feat-eu-2") == "feat-eu-2")
  }

  @Test func theEuBudgetIsThreeShorter() throws {
    #expect(try label("abcdefghijklmnop", region: us) == "abcdefghijklmnop")
    #expect(try label("abcdefghijklmno", region: eu) == "abcdefghijklmno")
    #expect(try label("abcdefghijklmnop", region: eu) == "abcdefghij-f39d")
  }

  @Test func aBudgetOfFourIsTheHashAloneForALongBranch() throws {
    #expect(try label("a-long-branch-name", owner: ownerWithBudget4) == "1743")
    #expect(try label("ab", owner: ownerWithBudget4) == "ab")
  }

  @Test(arguments: [(ownerWithBudget4 + "u", us), (ownerWithBudget4, eu)])
  func aBudgetUnderFourThrows(owner: String, region: String) {
    #expect(throws: (any Error).self) { try BoxLabel.derive(branch: "x", owner: owner, region: region) }
  }

  @Test(arguments: hogliLabels)
  func matchesHoglisDeriveLabel(_ c: LabelCase) throws {
    #expect(try BoxLabel.derive(branch: c.branch, owner: c.owner, region: c.region) == c.label)
  }
}
