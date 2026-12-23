import Foundation
import SwitchboardCore
import Testing

private struct PlanLine: Equatable, CustomStringConvertible {
  var part: Int
  var slot: Int
  var filter: String

  var description: String { "\(part) \(slot) \(filter)" }
}

/// Runs bin/lib/shard-plan with `tests` on stdin and a weights file that
/// holds `weights`.
private func plan(_ args: [String], weights: [(Int, String)] = [], tests: [String]) throws -> CommandResult {
  let scratch = try Repos()
  let file = "\(scratch.root)/weights"
  try weights.map { "\($0.0) \($0.1)\n" }.joined().write(toFile: file, atomically: true, encoding: .utf8)
  let script = Instance.root.appendingPathComponent("bin/lib/shard-plan").path
  let input = Data(tests.map { "\($0)\n" }.joined().utf8)
  return try runCommand("/bin/bash", [script] + args + [file], input: input, timeout: 30)
}

private func lines(_ r: CommandResult) -> [PlanLine] {
  r.stdout.split(separator: "\n").map { line in
    let f = line.split(separator: " ", maxSplits: 2).map(String.init)
    return PlanLine(part: Int(f[0]) ?? -1, slot: Int(f[1]) ?? -1, filter: f[2])
  }
}

/// The filter that swift test --filter gets for these suites of IntegrationTests.
private func filter(_ suites: String...) -> String {
  "^(" + suites.map { "IntegrationTests\\.\($0)" }.joined(separator: "|") + ")/"
}

private func matches(_ filter: String, _ test: String) throws -> Bool {
  try NSRegularExpression(pattern: filter).firstMatch(in: test, range: NSRange(test.startIndex..., in: test)) != nil
}

private let measure = "MacOnlyTests.MeasureTests/m()"

private let measureFilter = "^(MacOnlyTests\\.MeasureTests)/"

@Suite(.blocking(timeLimit: .seconds(60))) struct ShardPlanTests {
  /// With weights 100 to 30 and four shards in parts 1 and 2, each shard ends
  /// with 130. Part 3 runs the other targets, and then MeasureTests.
  @Test func threePartsSplitTheSuitesByWeightAcrossTheShardsOfTheFirstTwo() throws {
    let suites = ["FxATests", "FxBTests", "FxCTests", "FxDTests", "FxETests", "FxFTests", "FxGTests", "FxHTests"]
    let weights = Array(zip([100, 90, 80, 70, 60, 50, 40, 30], suites.map { "IntegrationTests.\($0)" }))
    let tests = suites.map { "IntegrationTests.\($0)/a()" } + ["SwitchboardCoreTests.FxUnitTests/u()", measure]

    let r = try plan(["2", "3"], weights: weights, tests: tests)

    #expect(r.status == 0, "\(r.stderr)")
    #expect(
      lines(r) == [
        PlanLine(part: 1, slot: 0, filter: filter("FxATests", "FxHTests")),
        PlanLine(part: 1, slot: 1, filter: filter("FxBTests", "FxGTests")),
        PlanLine(part: 2, slot: 0, filter: filter("FxCTests", "FxFTests")),
        PlanLine(part: 2, slot: 1, filter: filter("FxDTests", "FxETests")),
        PlanLine(part: 3, slot: 2, filter: "^(SwitchboardCoreTests\\.FxUnitTests)/"),
        PlanLine(part: 3, slot: 3, filter: measureFilter),
      ])
  }

  /// The suites of MacOnlyTests run in a process of their own, so the unit
  /// tests' time limits never wait behind tests that block threads.
  @Test func twoPartsRunEveryIntegrationSuiteInPartOneAndTheOtherTargetsInPartTwo() throws {
    let tests = [
      "MacOnlyTests.FxMacATests/a()", "MacOnlyTests.FxMacBTests/b()",
      "IntegrationTests.FxATests/a()", "IntegrationTests.FxBTests/b()", "IntegrationTests.FxCTests/c()",
      "SwitchboardCoreTests.FxU/u()", "SwitchboardServiceTests.FxS/s()", measure,
    ]

    let r = try plan(
      ["2", "2"],
      weights: [
        (90, "MacOnlyTests.FxMacATests"), (30, "IntegrationTests.FxATests"), (20, "IntegrationTests.FxBTests"),
        (10, "IntegrationTests.FxCTests"),
      ],
      tests: tests)

    #expect(r.status == 0, "\(r.stderr)")
    #expect(
      lines(r) == [
        PlanLine(part: 1, slot: 0, filter: filter("FxATests")),
        PlanLine(part: 1, slot: 1, filter: filter("FxBTests", "FxCTests")),
        PlanLine(part: 2, slot: 0, filter: "^(MacOnlyTests\\.FxMacATests|MacOnlyTests\\.FxMacBTests)/"),
        PlanLine(part: 2, slot: 2, filter: "^(SwitchboardCoreTests\\.FxU|SwitchboardServiceTests\\.FxS)/"),
        PlanLine(part: 2, slot: 3, filter: measureFilter),
      ])
  }

  @Test func everyTestMatchesExactlyOneFilterAcrossTheParts() throws {
    let tests =
      (1...9).flatMap { s in (1...3).map { "IntegrationTests.Fx\(s)Tests/t\($0)()" } }
      + ["IntegrationTests.FxOuter.Inner/n()", "SwitchboardAppTests.FxAppTests/a()", "SwitchboardCoreTests.FxCore/c()"]
      + ["MacOnlyTests.FxMacTests/a()", measure]

    let r = try plan(["3", "2"], tests: tests)

    #expect(r.status == 0, "\(r.stderr)")
    let filters = lines(r).map(\.filter)
    for test in tests {
      #expect(try filters.filter { try matches($0, test) }.count == 1, "\(test)")
    }
  }

  @Test func onePartRunsEveryProcessInPartOne() throws {
    let tests = [
      "IntegrationTests.FxATests/a()", "IntegrationTests.FxBTests/b()", "MacOnlyTests.FxMacTests/m()",
      "SwitchboardCoreTests.FxU/u()", measure,
    ]

    let r = try plan(
      ["2", "1"],
      weights: [(20, "IntegrationTests.FxATests"), (10, "IntegrationTests.FxBTests"), (5, "MacOnlyTests.FxMacTests")],
      tests: tests)

    #expect(r.status == 0, "\(r.stderr)")
    #expect(
      lines(r) == [
        PlanLine(part: 1, slot: 0, filter: filter("FxATests")),
        PlanLine(part: 1, slot: 1, filter: "^(IntegrationTests\\.FxBTests|MacOnlyTests\\.FxMacTests)/"),
        PlanLine(part: 1, slot: 2, filter: "^(SwitchboardCoreTests\\.FxU)/"),
        PlanLine(part: 1, slot: 3, filter: measureFilter),
      ])
  }

  /// FxATests and FxCTests give 45 s for 4 tests, so FxBTests' 5 tests weigh
  /// 56.25 s and FxBTests takes a shard alone. By test count alone, it would
  /// be the lightest suite.
  @Test func aSuiteTheWeightsDoNotListWeighsItsTestCountTimesTheMeanSecondsPerTest() throws {
    let tests =
      (1...3).map { "IntegrationTests.FxATests/a\($0)()" } + (1...5).map { "IntegrationTests.FxBTests/b\($0)()" }
      + ["IntegrationTests.FxCTests/c()", measure]

    let r = try plan(
      ["2", "1"], weights: [(30, "IntegrationTests.FxATests"), (15, "IntegrationTests.FxCTests")], tests: tests)

    #expect(r.status == 0, "\(r.stderr)")
    #expect(lines(r).first == PlanLine(part: 1, slot: 0, filter: filter("FxBTests")))
  }

  /// A CI part builds and lists only its own kind of test target. The parts
  /// still run every test once, because each list gives the lines that the
  /// whole list gives for its tests.
  @Test func theListsOfThePartsGiveTheSameLinesAsTheWholeList() throws {
    let integration = (1...7).map { "IntegrationTests.Fx\($0)Tests/a()" }
    let units = [
      "SwitchboardCoreTests.FxU/u()", "SwitchboardAppTests.FxA/a()", "MacOnlyTests.FxMacTests/a()", measure,
    ]
    let weights = (1...7).map { ($0 * 10, "IntegrationTests.Fx\($0)Tests") }

    let whole = try plan(["2", "3"], weights: weights, tests: integration + units)
    let first = try plan(["2", "3"], weights: weights, tests: integration)
    let last = try plan(["2", "3"], weights: weights, tests: units)

    for r in [whole, first, last] { #expect(r.status == 0, "\(r.stderr)") }
    #expect(lines(first).map(\.part) == [1, 1, 2, 2])
    #expect(lines(last).map(\.part) == [3, 3, 3])
    #expect(lines(whole) == lines(first) + lines(last))
  }

  @Test func anEmptyListExitsOne() throws {
    let r = try plan(["2", "2"], tests: [])

    #expect(r.status == 1)
    #expect(r.stdout == "")
    #expect(r.stderr.contains("no tests"), "\(r.stderr)")
  }

  @Test func aListOfMacOnlySuitesWithoutMeasureTestsExitsOne() throws {
    let r = try plan(["2", "2"], tests: ["MacOnlyTests.FxMacTests/a()"])

    #expect(r.status == 1)
    #expect(r.stdout == "")
    #expect(r.stderr.contains("no MacOnlyTests.MeasureTests suite"), "\(r.stderr)")
  }

  /// The "+" in the suite's name makes its filter match "FxTests" and
  /// "FxxTests", but not the suite itself. FxxTests's tests then match two
  /// filters, its own and the "Fx+Tests" one.
  @Test func aTestThatNoFilterOrTwoFiltersMatchExitsOneAndNamesIt() throws {
    let r = try plan(["2", "2"], tests: ["IntegrationTests.Fx+Tests/a()", "IntegrationTests.FxxTests/b()", measure])

    #expect(r.status == 1)
    #expect(r.stdout == "")
    #expect(r.stderr.contains("0 filters match IntegrationTests.Fx+Tests/a()"), "\(r.stderr)")
    #expect(r.stderr.contains("2 filters match IntegrationTests.FxxTests/b()"), "\(r.stderr)")
  }

  @Test(arguments: [["0", "2"], ["2", "0"], ["x", "2"], ["2", "1.5"], ["2"]])
  func aBadArgumentExitsTwo(_ args: [String]) throws {
    let r = try plan(args, tests: [measure])

    #expect(r.status == 2)
    #expect(r.stdout == "")
  }
}
