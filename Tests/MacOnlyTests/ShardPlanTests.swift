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

/// The value that use_part_targets gives SB_TEST_TARGETS for a part.
private func partTargets(_ part: String, of parts: String) throws -> String {
  let helper = Instance.root.appendingPathComponent("bin/lib/swift-testing.sh").path
  let script =
    "set -euo pipefail; source \(shellQuote(helper)); use_part_targets \(part) \(parts); printf %s \"$SB_TEST_TARGETS\""
  let r = try runCommand("/bin/bash", ["-c", script], timeout: 30)
  try #require(r.status == 0, "\(r.stderr)")
  return r.stdout
}

/// The targets of the repo's Package.swift and their types. `testTargets` is SB_TEST_TARGETS. A scratch folder of its
/// own keeps the call from waiting for the build folder's lock.
private func packageTargets(_ testTargets: String?) throws -> [String: String] {
  let scratch = try Repos()
  var env = ProcessInfo.processInfo.environment
  env["SB_TEST_TARGETS"] = testTargets
  let r = try runCommand(
    "/usr/bin/env",
    [
      "swift", "package", "--package-path", Instance.root.path, "--scratch-path", "\(scratch.root)/build",
      "dump-package",
    ],
    env: env, timeout: 45)
  try #require(r.status == 0, "\(r.stderr)")
  let package = try JSONDecoder().decode(JSON.self, from: Data(r.stdout.utf8))
  let targets = try #require(package["targets"]?.array)
  return Dictionary(uniqueKeysWithValues: targets.map { ($0["name"]?.string ?? "", $0["type"]?.string ?? "") })
}

private let measure = "MacOnlyTests.MeasureTests/m()"

private let measureFilter = "^(MacOnlyTests\\.MeasureTests)/"

@Suite(.blocking(timeLimit: .seconds(60))) struct ShardPlanTests {
  /// With weights 100 to 30 and four shards in parts 1 and 2, each shard ends
  /// with 130. Part 3 runs the unit tests, and part 4 runs MeasureTests.
  @Test func fourPartsSplitTheSuitesByWeightAcrossTheShardsOfTheFirstTwo() throws {
    let suites = ["FxATests", "FxBTests", "FxCTests", "FxDTests", "FxETests", "FxFTests", "FxGTests", "FxHTests"]
    let weights = Array(zip([100, 90, 80, 70, 60, 50, 40, 30], suites.map { "IntegrationTests.\($0)" }))
    let tests = suites.map { "IntegrationTests.\($0)/a()" } + ["SwitchboardCoreTests.FxUnitTests/u()", measure]

    let r = try plan(["2", "4"], weights: weights, tests: tests)

    #expect(r.status == 0, "\(r.stderr)")
    #expect(
      lines(r) == [
        PlanLine(part: 1, slot: 0, filter: filter("FxATests", "FxHTests")),
        PlanLine(part: 1, slot: 1, filter: filter("FxBTests", "FxGTests")),
        PlanLine(part: 2, slot: 0, filter: filter("FxCTests", "FxFTests")),
        PlanLine(part: 2, slot: 1, filter: filter("FxDTests", "FxETests")),
        PlanLine(part: 3, slot: 2, filter: "^(SwitchboardCoreTests\\.FxUnitTests)/"),
        PlanLine(part: 4, slot: 3, filter: measureFilter),
      ])
  }

  /// SwitchboardServiceTests shares slots 0 and 1 of its part, and the other unit test
  /// targets of that part run in a process of their own. In the last part, so do
  /// the suites of MacOnlyTests, so the time limits of the app tests and the core
  /// tests never wait behind tests that block threads.
  @Test func threePartsRunIntegrationThenTheUnitTestsThenTheTestsThatNeedTheApp() throws {
    let tests = [
      "MacOnlyTests.FxMacATests/a()", "MacOnlyTests.FxMacBTests/b()",
      "IntegrationTests.FxATests/a()", "IntegrationTests.FxBTests/b()", "IntegrationTests.FxCTests/c()",
      "SwitchboardCoreTests.FxU/u()", "SwitchboardInboxTests.FxI/i()", "SwitchboardServiceTests.FxS/s()",
      "SwitchboardServiceTests.FxT/t()", "SwitchboardServiceTests.FxT/u()", "SwitchboardAppTests.FxA/a()",
      "SwitchboardAgentTests.FxG/g()", "SwitchboardDataTests.FxD/d()", "SwitchboardForgeTests.FxF/f()",
      "SwitchboardWaitsTests.FxW/w()", measure,
    ]

    let r = try plan(
      ["2", "3"],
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
        PlanLine(part: 2, slot: 0, filter: "^(SwitchboardServiceTests\\.FxT)/"),
        PlanLine(part: 2, slot: 1, filter: "^(SwitchboardServiceTests\\.FxS)/"),
        PlanLine(part: 2, slot: 2, filter: "^(SwitchboardCoreTests\\.FxU|SwitchboardInboxTests\\.FxI)/"),
        PlanLine(part: 3, slot: 0, filter: "^(MacOnlyTests\\.FxMacATests|MacOnlyTests\\.FxMacBTests)/"),
        PlanLine(
          part: 3, slot: 1,
          filter:
            "^(SwitchboardAgentTests\\.FxG|SwitchboardDataTests\\.FxD|SwitchboardForgeTests\\.FxF|SwitchboardWaitsTests\\.FxW)/"
        ),
        PlanLine(part: 3, slot: 2, filter: "^(SwitchboardAppTests\\.FxA)/"),
        PlanLine(part: 3, slot: 3, filter: measureFilter),
      ])
  }

  @Test func withOneShardTheLastPartsCoreTestsJoinTheAppTests() throws {
    let r = try plan(
      ["1", "3"],
      tests: ["SwitchboardAppTests.FxA/a()", "SwitchboardWaitsTests.FxW/w()", "MacOnlyTests.FxMacTests/a()", measure])

    #expect(r.status == 0, "\(r.stderr)")
    #expect(
      lines(r) == [
        PlanLine(part: 3, slot: 0, filter: "^(MacOnlyTests\\.FxMacTests)/"),
        PlanLine(part: 3, slot: 1, filter: "^(SwitchboardAppTests\\.FxA|SwitchboardWaitsTests\\.FxW)/"),
        PlanLine(part: 3, slot: 2, filter: measureFilter),
      ])
  }

  /// The CI runner has 3 CPUs, so more processes make the tests that limit their own time fail.
  @Test(arguments: [("1", [0, 1]), ("2", [0, 1, 2]), ("4", [0, 1, 4])])
  func theServiceTestsShareAtMostTwoSlots(_ shards: String, _ slots: [Int]) throws {
    let tests = ["SwitchboardCoreTests.FxU/u()"] + (1...8).map { "SwitchboardServiceTests.Fx\($0)/s()" }

    let r = try plan([shards, "3"], tests: tests)

    #expect(r.status == 0, "\(r.stderr)")
    #expect(lines(r).map(\.part) == slots.map { _ in 2 })
    #expect(lines(r).map(\.slot) == slots)
  }

  @Test func everyTestMatchesExactlyOneFilterAcrossTheParts() throws {
    let tests =
      (1...9).flatMap { s in (1...3).map { "IntegrationTests.Fx\(s)Tests/t\($0)()" } }
      + ["IntegrationTests.FxOuter.Inner/n()", "SwitchboardAppTests.FxAppTests/a()", "SwitchboardCoreTests.FxCore/c()"]
      + ["SwitchboardServiceTests.FxS/s()", "MacOnlyTests.FxMacTests/a()", measure]

    let r = try plan(["3", "3"], tests: tests)

    #expect(r.status == 0, "\(r.stderr)")
    let filters = lines(r).map(\.filter)
    for test in tests {
      #expect(try filters.filter { try matches($0, test) }.count == 1, "\(test)")
    }
  }

  @Test func onePartRunsEveryProcessInPartOne() throws {
    let tests = [
      "IntegrationTests.FxATests/a()", "IntegrationTests.FxBTests/b()", "MacOnlyTests.FxMacTests/m()",
      "SwitchboardAgentTests.FxG/g()", "SwitchboardCoreTests.FxU/u()", "SwitchboardServiceTests.FxS/s()", measure,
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
        PlanLine(
          part: 1, slot: 2,
          filter: "^(SwitchboardAgentTests\\.FxG|SwitchboardCoreTests\\.FxU|SwitchboardServiceTests\\.FxS)/"),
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
    let core = ["SwitchboardCoreTests.FxU/u()"] + (1...3).map { "SwitchboardServiceTests.Fx\($0)/s()" }
    let app = ["SwitchboardAppTests.FxA/a()", "MacOnlyTests.FxMacTests/a()", measure]
    let weights = (1...7).map { ($0 * 10, "IntegrationTests.Fx\($0)Tests") }

    let whole = try plan(["2", "4"], weights: weights, tests: integration + core + app)
    let first = try plan(["2", "4"], weights: weights, tests: integration)
    let middle = try plan(["2", "4"], weights: weights, tests: core)
    let last = try plan(["2", "4"], weights: weights, tests: app)

    for r in [whole, first, middle, last] { #expect(r.status == 0, "\(r.stderr)") }
    #expect(lines(first).map(\.part) == [1, 1, 2, 2])
    #expect(lines(middle).map(\.part) == [3, 3, 3])
    #expect(lines(last).map(\.part) == [4, 4, 4])
    #expect(lines(whole) == lines(first) + lines(middle) + lines(last))
  }

  /// CI checks a target for warnings only in a part that builds it, and runs a test only in the part that both builds
  /// it and plans it. Reads the repo's own Package.swift, so a new target that no part builds fails here.
  /// A PR runs only the last two parts, so those two must build every target but IntegrationTests.
  @Test func thePartsBuildEveryTargetAndRunEachTestTargetWhereTheyBuildIt() throws {
    let whole = try packageTargets(nil)
    let parts = try ["1", "2", "3"].map { try packageTargets(partTargets($0, of: "3")) }

    #expect(Set(parts[1].keys).union(parts[2].keys) == Set(whole.keys).subtracting(["IntegrationTests"]))
    #expect(parts[1]["SwitchboardApp"] == nil, "the part before the last builds the app")
    let testTargets = whole.filter { $0.value == "test" }.map(\.key)
    #expect(testTargets.contains("MacOnlyTests") && testTargets.contains("SwitchboardAppTests"))
    for target in testTargets {
      let tests = target == "MacOnlyTests" ? ["MacOnlyTests.FxTests/a()", measure] : ["\(target).FxTests/a()"]
      let r = try plan(["2", "3"], tests: tests)
      #expect(r.status == 0, "\(r.stderr)")
      let builtIn = (1...3).filter { parts[$0 - 1][target] != nil }
      #expect(Set(lines(r).map(\.part)) == Set(builtIn) && builtIn.count == 1, "\(target) is built in \(builtIn)")
    }
  }

  @Test func anEmptyListExitsOne() throws {
    let r = try plan(["2", "3"], tests: [])

    #expect(r.status == 1)
    #expect(r.stdout == "")
    #expect(r.stderr.contains("no tests"), "\(r.stderr)")
  }

  @Test func aListOfMacOnlySuitesWithoutMeasureTestsExitsOne() throws {
    let r = try plan(["2", "3"], tests: ["MacOnlyTests.FxMacTests/a()"])

    #expect(r.status == 1)
    #expect(r.stdout == "")
    #expect(r.stderr.contains("no MacOnlyTests.MeasureTests suite"), "\(r.stderr)")
  }

  /// The "+" in the suite's name makes its filter match "FxTests" and
  /// "FxxTests", but not the suite itself. FxxTests's tests then match two
  /// filters, its own and the "Fx+Tests" one.
  @Test func aTestThatNoFilterOrTwoFiltersMatchExitsOneAndNamesIt() throws {
    let r = try plan(["2", "3"], tests: ["IntegrationTests.Fx+Tests/a()", "IntegrationTests.FxxTests/b()", measure])

    #expect(r.status == 1)
    #expect(r.stdout == "")
    #expect(r.stderr.contains("0 filters match IntegrationTests.Fx+Tests/a()"), "\(r.stderr)")
    #expect(r.stderr.contains("2 filters match IntegrationTests.FxxTests/b()"), "\(r.stderr)")
  }

  @Test(arguments: [["0", "3"], ["2", "0"], ["2", "2"], ["x", "3"], ["2", "3.5"], ["2"]])
  func aBadArgumentExitsTwo(_ args: [String]) throws {
    let r = try plan(args, tests: [measure])

    #expect(r.status == 2)
    #expect(r.stdout == "")
  }
}
