import Foundation
import SwitchboardCore
import Testing

private let readme = "README.md"

/// The parts that a PR runs, of the 5 that `CIJobsRepo.run` passes by default.
private let prParts = [4, 5]

private let appFile = "Sources/SwitchboardApp/App.swift"
private let coreFile = "Sources/SwitchboardCore/Core.swift"
private let unitTestFile = "Tests/SwitchboardCoreTests/FxCoreTests.swift"
private let integrationFile = "Tests/IntegrationTests/FxCLITests.swift"

private func byName(_ name: String) -> [String: Any] { ["byName": [name, NSNull()] as [Any]] }

private func targetDependency(_ name: String) -> [String: Any] { ["target": [name, NSNull()] as [Any]] }

private func product(_ name: String, _ package: String) -> [String: Any] {
  ["product": [name, package, NSNull(), NSNull()] as [Any]]
}

private func target(
  _ name: String, _ type: String, path: String? = nil, exclude: [String] = [], _ dependencies: [[String: Any]]
) -> [String: Any] {
  [
    "name": name, "type": type, "path": path.map { $0 as Any } ?? NSNull(), "exclude": exclude,
    "dependencies": dependencies, "resources": [Any](), "settings": [Any](),
  ]
}

/// The fake package's targets, and `extra`.
private func packageTargets(
  appPath: String? = nil, extra: [[String: Any]] = []
) -> [[String: Any]] {
  [
    target(
      "SwitchboardCore", "regular",
      [product("cmark-gfm", "swift-cmark"), product("cmark-gfm-extensions", "swift-cmark")]),
    target("SwitchboardCoreKit", "regular", [byName("SwitchboardCore")]),
    target("SwitchboardService", "regular", [byName("SwitchboardCore")]),
    target("sbd", "executable", [byName("SwitchboardService")]),
    target("sb", "executable", [byName("SwitchboardCore")]),
    target(
      "SwitchboardApp", "executable", path: appPath,
      [byName("SwitchboardCore"), byName("SwitchboardCoreKit"), product("SwiftTerm", "SwiftTerm")]),
    target("SwitchboardCoreTests", "test", exclude: ["Fixtures"], [byName("SwitchboardCore")]),
    target("SwitchboardServiceTests", "test", [byName("SwitchboardService"), byName("SwitchboardCore")]),
    target("SwitchboardAppTests", "test", [byName("SwitchboardApp"), byName("SwitchboardCore")]),
    target(
      "IntegrationTests", "test", exclude: ["Fixtures"],
      [byName("SwitchboardCore"), byName("sbd"), byName("sb")]),
  ] + extra
}

private func executableProduct(_ name: String, _ target: String) -> [String: Any] {
  ["name": name, "targets": [target], "type": ["executable": NSNull()]]
}

/// The package as `swift package dump-package` prints it, with an executable product for each of the repo's executable
/// targets.
private func packageJSON(_ targets: [[String: Any]], extraProducts: [[String: Any]] = []) throws -> Data {
  let products =
    [
      executableProduct("Switchboard", "SwitchboardApp"), executableProduct("sbd", "sbd"),
      executableProduct("sb", "sb"),
    ] + extraProducts
  let package: [String: Any] = ["name": "Switchboard", "products": products, "targets": targets]
  return try JSONSerialization.data(withJSONObject: package, options: [.prettyPrinted, .sortedKeys])
}

/// The repo files that every test starts with. No file names another file's path. bin/test-gui builds the products
/// without the tests. bin/lib/swift-testing.sh defines build_tests, which bin/test-gui does not call.
private let baselineFiles: [String: String] = [
  "Package.swift": "// swift-tools-version: 6.0\n",
  readme: "# Fixture\n",
  "docs/x.md": "# X\n",
  "Sources/SwitchboardCore/Core.swift": "public func fxCore() -> Int { 1 }\n",
  "Sources/SwitchboardCoreKit/Kit.swift": "import SwitchboardCore\n\npublic func fxKit() -> Int { fxCore() }\n",
  "Sources/SwitchboardService/Service.swift":
    "import SwitchboardCore\n\npublic func fxService() -> Int { fxCore() }\n",
  "Sources/sbd/main.swift": "import SwitchboardService\n\nprint(fxService())\n",
  "Sources/sb/main.swift": "import SwitchboardCore\n\nprint(fxCore())\n",
  "Sources/SwitchboardApp/App.swift": "import SwitchboardCore\n\nlet fxLaunched = fxCore()\n",
  "Sources/SwitchboardApp/Info.plist": "<plist/>\n",
  "Tests/SwitchboardCoreTests/FxCoreTests.swift": suiteFile("FxCoreTests", "parses"),
  "Tests/SwitchboardCoreTests/Fixtures/sample.json": "{}\n",
  "Tests/SwitchboardServiceTests/FxServiceTests.swift": suiteFile("FxServiceTests", "starts"),
  "Tests/SwitchboardAppTests/FxAppTests.swift": suiteFile("FxAppTests", "opens"),
  "Tests/IntegrationTests/FxCLITests.swift": suiteFile("FxCLITests", "lists"),
  "Tests/IntegrationTests/Fixtures/reap": "#!/bin/sh\nexit 0\n",
  "Tests/smoke-suites": "# Smoke suites\nIntegrationTests.FxCLITests\n",
  "Tests/GUI/received-bytes-stub": "#!/bin/sh\ncat\n",
  "bin/test": "#!/bin/sh\nexit 0\n",
  "bin/test-gui": "#!/bin/bash\nsource bin/lib/swift-testing.sh\nswift build --product Switchboard\n",
  "bin/lib/swift-testing.sh": "build_tests() { swift build --build-tests \"$@\"; }\n",
  ".github/workflows/test.yml": "name: Test\n",
]

/// What one run of bin/lib/ci-jobs printed.
private struct CIJobs {
  let result: CommandResult

  var outputs: [String: String] {
    var found: [String: String] = [:]
    for line in result.stdout.split(separator: "\n") {
      guard let eq = line.firstIndex(of: "=") else { continue }
      found[String(line[..<eq])] = String(line[line.index(after: eq)...])
    }
    return found
  }

  var parts: [Int]? {
    outputs["parts"].flatMap { try? JSONDecoder().decode([Int].self, from: Data($0.utf8)) }
  }

  var gui: Bool? { bool("gui") }
  var linux: Bool? { bool("linux") }

  private func bool(_ output: String) -> Bool? {
    switch outputs[output] {
    case "true": true
    case "false": false
    default: nil
    }
  }
}

/// A scratch repo with the baseline files, and a package JSON file outside it.
private final class CIJobsRepo {
  let repos: Repos
  let dir: String
  let packagePath: String

  init(
    files: [String: String] = [:], targets: [[String: Any]] = packageTargets(), extraProducts: [[String: Any]] = []
  ) throws {
    repos = try Repos()
    dir = "\(repos.root)/repo"
    packagePath = "\(repos.root)/package.json"
    for (path, text) in baselineFiles.merging(files, uniquingKeysWith: { $1 }) { try write(path, text) }
    try packageJSON(targets, extraProducts: extraProducts).write(to: URL(fileURLWithPath: packagePath))
  }

  func write(_ path: String, _ text: String) throws {
    let full = "\(dir)/\(path)"
    try FileManager.default.createDirectory(
      atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: full, atomically: true, encoding: .utf8)
  }

  /// Replaces the package JSON file with `text`, or removes it when `text` is nil.
  func setPackage(_ text: String?) throws {
    try? FileManager.default.removeItem(atPath: packagePath)
    if let text { try text.write(toFile: packagePath, atomically: true, encoding: .utf8) }
  }

  /// Runs bin/lib/ci-jobs from the repo with `paths` on stdin, one per line. `count` defaults to the number of
  /// non-empty paths. A nil `parts` leaves SB_CI_PARTS unset.
  func run(_ paths: [String], count: Int? = nil, parts: String? = "5") throws -> CIJobs {
    try run("pr", paths, count: count, parts: parts)
  }

  func run(_ mode: String, _ paths: [String], count: Int? = nil, parts: String? = "5") throws -> CIJobs {
    var env = ProcessInfo.processInfo.environment
    env.removeValue(forKey: "SB_CI_PARTS")
    if let parts { env["SB_CI_PARTS"] = parts }
    let script = Instance.root.appendingPathComponent("bin/lib/ci-jobs").path
    let listed = count ?? paths.filter { !$0.isEmpty }.count
    let input = Data(paths.map { "\($0)\n" }.joined().utf8)
    let result = try runCommand(
      "/bin/bash", [script, mode, String(listed), packagePath], env: env, input: input, timeout: 30, cwd: dir)
    return CIJobs(result: result)
  }

  /// The paths that bin/lib/integration-unread prints, which the Linux jobs delete.
  func unread(_ paths: [String]) throws -> [String] {
    let script = Instance.root.appendingPathComponent("bin/lib/integration-unread").path
    let input = Data(paths.map { "\($0)\n" }.joined().utf8)
    let result = try runCommand("/bin/bash", [script, packagePath], input: input, timeout: 30, cwd: dir)
    try #require(result.status == 0, "\(result.stderr)")
    return result.stdout.split(separator: "\n").map(String.init)
  }
}

/// Checks the jobs that a run picked. A PR run that falls back prints the same jobs as an app change, so `fallback`
/// says whether the run fell back.
private func expectJobs(
  _ run: CIJobs, parts: [Int], gui: Bool, fallback: Bool = false, sourceLocation: SourceLocation = #_sourceLocation
) {
  #expect(run.result.status == 0, "\(run.result.stderr)", sourceLocation: sourceLocation)
  #expect(run.parts == parts, "\(run.result.stdout)\n\(run.result.stderr)", sourceLocation: sourceLocation)
  #expect(run.gui == gui, "\(run.result.stdout)\n\(run.result.stderr)", sourceLocation: sourceLocation)
  #expect(
    run.result.stderr.contains("so the last two parts and gui-test run") == fallback, "\(run.result.stderr)",
    sourceLocation: sourceLocation)
}

/// Checks that a PR run whose changes the rules cannot map runs the last two parts and gui-test.
private func expectFallback(_ run: CIJobs, sourceLocation: SourceLocation = #_sourceLocation) {
  expectJobs(run, parts: prParts, gui: true, fallback: true, sourceLocation: sourceLocation)
}

private func expectNoJob(_ run: CIJobs, sourceLocation: SourceLocation = #_sourceLocation) {
  expectJobs(run, parts: [], gui: false, sourceLocation: sourceLocation)
  expectLinux(run, false, sourceLocation: sourceLocation)
}

private func expectLinux(_ run: CIJobs, _ linux: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
  #expect(run.linux == linux, "\(run.result.stdout)\n\(run.result.stderr)", sourceLocation: sourceLocation)
}

/// Paths that no package target holds.
private let pathsOutsideEveryTarget = [
  "Package.swift", "Package.resolved", ".github/workflows/test.yml", "bin/test", "bin/test-gui",
  "bin/lib/swift-testing.sh", "Tests/smoke-suites", "Tests/GUI/received-bytes-stub", "Tests/Shared.swift",
  "Sources/FxUnlisted/Thing.swift",
]

/// Paths that a target holds but that are not Swift sources it compiles.
private let pathsInsideATargetThatAreNotSources = [
  "Sources/SwitchboardApp/Info.plist", "Sources/SwitchboardApp/Notes.md",
  "Tests/SwitchboardCoreTests/Fixtures/sample.json", "Tests/SwitchboardCoreTests/Fixtures/Nested/Thing.swift",
  "Tests/IntegrationTests/Fixtures/reap", "Tests/IntegrationTests/Fixtures/Stub.swift",
]

private let rootMarkdown = [readme, "FxNotes.md", "-fxnotes.md"]

@Suite(.blocking(timeLimit: .seconds(60))) struct CIJobsTests {
  // MARK: Ready PRs

  @Test(arguments: [
    appFile, coreFile, "Sources/SwitchboardCoreKit/Kit.swift", "Sources/SwitchboardService/Service.swift",
    "Sources/sbd/main.swift", "Sources/sb/main.swift",
  ])
  func aSourceFileRunsTheLastTwoPartsAndGuiTest(_ path: String) throws {
    let repo = try CIJobsRepo()

    expectJobs(try repo.run([path]), parts: prParts, gui: true)
  }

  /// gui-test builds the products without the tests, so a test change does not need it.
  @Test(arguments: [
    unitTestFile, "Tests/SwitchboardServiceTests/FxServiceTests.swift", "Tests/SwitchboardAppTests/FxAppTests.swift",
    integrationFile,
  ])
  func aTestSwiftFileRunsTheLastTwoPartsOnly(_ path: String) throws {
    let repo = try CIJobsRepo()

    expectJobs(try repo.run([path]), parts: prParts, gui: false)
  }

  @Test(arguments: [
    ([appFile, unitTestFile], true, false),
    ([unitTestFile, integrationFile], false, false),
    ([appFile, integrationFile], true, false),
    ([appFile, readme], true, false),
    ([unitTestFile, "docs/x.md"], true, true),
    ([appFile, "Tests/IntegrationTests/Fixtures/reap"], true, true),
  ])
  func aChangeRunsTheUnionOfWhatItsPathsRun(_ paths: [String], _ gui: Bool, _ fallback: Bool) throws {
    let repo = try CIJobsRepo()

    expectJobs(try repo.run(paths), parts: prParts, gui: gui, fallback: fallback)
  }

  // MARK: Paths that no rule shows irrelevant

  @Test(arguments: pathsOutsideEveryTarget)
  func aPathOutsideEveryTargetRunsTheLastTwoPartsAndGuiTest(_ path: String) throws {
    let repo = try CIJobsRepo()

    expectFallback(try repo.run([path]))
  }

  /// A target's excluded Fixtures folder holds files that tests read at run time, Swift files included.
  @Test(arguments: pathsInsideATargetThatAreNotSources)
  func aNonSourceFileInsideATargetRunsTheLastTwoPartsAndGuiTest(_ path: String) throws {
    let repo = try CIJobsRepo()

    expectFallback(try repo.run([path]))
  }

  /// Only Markdown at the repo root can skip a job.
  @Test(arguments: [
    "docs/x.md", "docs/sub/y.md", ".github/FxNotes.md", "Tests/IntegrationTests/Fixtures/notes.md", "bin/FxNotes.md",
  ])
  func markdownOutsideTheRootRunsTheLastTwoPartsAndGuiTest(_ path: String) throws {
    let repo = try CIJobsRepo()

    expectFallback(try repo.run([path]))
  }

  // MARK: The Linux integration jobs

  /// IntegrationTests uses Core through sbd, so the rule follows more than its direct dependencies.
  @Test(arguments: [
    coreFile, "Sources/SwitchboardService/Service.swift", "Sources/sb/main.swift", integrationFile,
    "Tests/IntegrationTests/Fixtures/reap", "Tests/SwitchboardCoreTests/Fixtures/sample.json",
    "Tests/SwitchboardCoreTests/Fixtures/Nested/Thing.swift", "docs/manager.md", "prompts/explain.md", "bin/test",
    "bin/lib/swift-testing.sh", "Package.swift", "Package.resolved", ".github/workflows/linux.yml",
    ".github/workflows/linux-integration.yml", "Tests/shard-weights", "Sources/FxUnlisted/Thing.swift",
  ])
  func aFileThatIntegrationTestsCanReadRunsTheLinuxJobs(_ path: String) throws {
    let repo = try CIJobsRepo()

    expectLinux(try repo.run([path]), true)
    expectLinux(try repo.run([appFile, path, "docs/x.md"]), true)
  }

  @Test(arguments: [
    appFile, "Sources/SwitchboardApp/Info.plist", "Sources/SwitchboardCoreKit/Kit.swift", unitTestFile,
    "Tests/SwitchboardServiceTests/FxServiceTests.swift", "docs/x.md", "docs/images/board.png",
  ])
  func aFileThatIntegrationTestsNeverReadsRunsNoLinuxJob(_ path: String) throws {
    let repo = try CIJobsRepo()

    expectLinux(try repo.run([path]), false)
    expectLinux(try repo.run([path, readme]), false)
  }

  /// ci-jobs drops root Markdown files before it calls integration-unread, so only this test covers that rule.
  @Test func theLinuxJobsDeleteOnlyTheFilesThatIntegrationTestsNeverReads() throws {
    let repo = try CIJobsRepo()

    let unread = try repo.unread([
      readme, "docs/x.md", "docs/manager.md", appFile, coreFile, "Tests/SwitchboardCoreTests/Fixtures/sample.json",
    ])

    #expect(unread == [readme, "docs/x.md", appFile])
  }

  /// A target can sit in another target's folder. The inner target holds the file.
  @Test func aFileOfATargetInsideAnotherTargetsFolderFollowsTheInnerTarget() throws {
    let repo = try CIJobsRepo(
      targets: packageTargets(extra: [
        target("FxInner", "regular", path: "Sources/SwitchboardCore/Inner", []),
        target("FxInnerTests", "test", [byName("FxInner")]),
      ]))

    expectLinux(try repo.run(["Sources/SwitchboardCore/Inner/Thing.swift"]), false)
  }

  @Test func aCountMismatchRunsTheLinuxJobs() throws {
    let repo = try CIJobsRepo()

    expectLinux(try repo.run([appFile], count: 2), true)
    expectLinux(try repo.run([appFile], count: 0), true)
  }

  @Test(arguments: [nil, "", "not json", "{}", "{\"targets\": []}"] as [String?])
  func aPackageWithoutIntegrationTestsRunsTheLinuxJobs(_ text: String?) throws {
    let repo = try CIJobsRepo()
    try repo.setPackage(text)

    expectLinux(try repo.run([appFile]), true)
  }

  @Test func aPackageThatLeavesIntegrationTestsOutRunsTheLinuxJobs() throws {
    let repo = try CIJobsRepo(targets: packageTargets().filter { $0["name"] as? String != "IntegrationTests" })

    expectLinux(try repo.run([appFile]), true)
  }

  /// A merge to main runs the Linux jobs, so the scheduled run leaves them out.
  @Test func aFullRunRunsNoLinuxJob() throws {
    let repo = try CIJobsRepo()

    expectLinux(try repo.run("full", [coreFile]), false)
  }

  // MARK: Markdown

  @Test(arguments: ["pr", "draft"], rootMarkdown)
  func markdownAtTheRepoRootRunsNoJob(_ mode: String, _ path: String) throws {
    let repo = try CIJobsRepo()
    if mode != "pr" { try repo.setPackage(nil) }

    expectNoJob(try repo.run(mode, [path]))
  }

  @Test func rootMarkdownRunsNoJobWithAPackageThatJqCannotRead() throws {
    let repo = try CIJobsRepo()
    try repo.setPackage("not json")

    expectNoJob(try repo.run([readme]))
  }

  // MARK: Counts

  /// A rename lists its old path and its new path for a count of 1.
  @Test func aListLongerThanTheCountRunsTheLastTwoPartsAndGuiTest() throws {
    let repo = try CIJobsRepo()

    expectFallback(try repo.run([unitTestFile, integrationFile], count: 1))
  }

  @Test func aListShorterThanTheCountRunsTheLastTwoPartsAndGuiTest() throws {
    let repo = try CIJobsRepo()

    expectFallback(try repo.run([readme], count: 2))
  }

  @Test(arguments: [[unitTestFile], [readme], [String]()])
  func aCountOfZeroRunsTheLastTwoPartsAndGuiTest(_ paths: [String]) throws {
    let repo = try CIJobsRepo()

    expectFallback(try repo.run(paths, count: 0))
  }

  @Test(arguments: [0, 2])
  func anEmptyListRunsTheLastTwoPartsAndGuiTest(_ count: Int) throws {
    let repo = try CIJobsRepo()

    expectFallback(try repo.run([], count: count))
  }

  @Test func blankLinesDoNotCountAsPaths() throws {
    let repo = try CIJobsRepo()

    expectJobs(try repo.run([unitTestFile, ""], count: 1), parts: prParts, gui: false)
  }

  // MARK: Drafts and full runs

  /// The workflow writes no package JSON for a draft.
  @Test(arguments: [[coreFile], [appFile], ["Package.swift"], [readme]])
  func aDraftRunsNoJob(_ paths: [String]) throws {
    let repo = try CIJobsRepo()
    try repo.setPackage(nil)

    expectNoJob(try repo.run("draft", paths))
  }

  /// The workflow lists no path and writes no package JSON for a run whose commit another run tests.
  @Test func aRunThatAnotherRunCoversRunsNoJob() throws {
    let repo = try CIJobsRepo()
    try repo.setPackage(nil)

    expectNoJob(try repo.run("none", [], count: 0))
  }

  @Test func aDraftWithACountMismatchRunsNoJob() throws {
    let repo = try CIJobsRepo()

    expectNoJob(try repo.run("draft", [coreFile], count: 0))
  }

  /// The workflow lists no path and writes no package JSON for a full run.
  @Test(arguments: [[], [readme]] as [[String]])
  func aFullRunRunsEveryMacOSJob(_ paths: [String]) throws {
    let repo = try CIJobsRepo()
    try repo.setPackage(nil)

    expectJobs(try repo.run("full", paths), parts: [1, 2, 3, 4, 5], gui: true)
  }

  // MARK: Package JSON

  @Test(arguments: [nil, "", "not json", "{}", "{\"targets\": 3}", "{\"targets\": []}"] as [String?])
  func aPackageThatDoesNotDescribeTheTargetsRunsTheLastTwoPartsAndGuiTest(_ text: String?) throws {
    let repo = try CIJobsRepo()
    try repo.setPackage(text)

    expectFallback(try repo.run([unitTestFile]))
  }

  @Test(arguments: ["Sources/FxAppFolder", "Sources/FxAppFolder/"])
  func aTargetsExplicitPathHoldsItsFiles(_ appPath: String) throws {
    let repo = try CIJobsRepo(
      files: ["Sources/FxAppFolder/App.swift": "let fxApp = 1\n"], targets: packageTargets(appPath: appPath))

    expectJobs(try repo.run(["Sources/FxAppFolder/App.swift"]), parts: prParts, gui: true)
  }

  /// With an explicit path, the app's default folder belongs to no target.
  @Test func aFileInATargetsDefaultFolderIsOutsideEveryTargetWhenTheTargetHasAnExplicitPath() throws {
    let repo = try CIJobsRepo(targets: packageTargets(appPath: "Sources/FxAppFolder"))

    expectFallback(try repo.run([appFile]))
  }

  // MARK: Libraries that only tests use

  /// A library in `folder`. The unit tests use it.
  private static func helperTargets(
    in folder: String = "Tests", extra: [[String: Any]] = []
  ) -> [[String: Any]] {
    packageTargets(
      extra: [
        target("FxTestSupport", "regular", path: "\(folder)/FxTestSupport", [byName("SwitchboardCore")]),
        target("FxHelperTests", "test", [byName("FxTestSupport")]),
      ] + extra)
  }

  private static let helperFile = "Tests/FxTestSupport/Helpers.swift"

  @Test(arguments: ["Tests", "Sources"])
  func aLibraryThatOnlyUnitTestsUseRunsTheLastTwoPartsOnly(_ folder: String) throws {
    let repo = try CIJobsRepo(targets: Self.helperTargets(in: folder))

    expectJobs(try repo.run(["\(folder)/FxTestSupport/Helpers.swift"]), parts: prParts, gui: false)
  }

  /// Both libraries are regular targets, and only tests use the outer one.
  @Test func aLibraryThatOnlyATestLibraryUsesRunsTheLastTwoPartsOnly() throws {
    let repo = try CIJobsRepo(
      targets: Self.helperTargets(extra: [
        target("FxOuterSupport", "regular", path: "Tests/FxOuterSupport", [byName("FxTestSupport")]),
        target("FxOuterTests", "test", [byName("FxOuterSupport")]),
      ]))

    expectJobs(try repo.run([Self.helperFile]), parts: prParts, gui: false)
  }

  /// The tool reaches the library only through another library.
  @Test func aLibraryThatAnExecutableReachesThroughAnotherRunsGuiTest() throws {
    let repo = try CIJobsRepo(
      targets: Self.helperTargets(extra: [
        target("FxOuterSupport", "regular", path: "Tests/FxOuterSupport", [byName("FxTestSupport")]),
        target("FxTool", "executable", [byName("FxOuterSupport")]),
      ]))

    expectJobs(try repo.run([Self.helperFile]), parts: prParts, gui: true)
  }

  /// The library is in the Tests folder, but gui-test builds it into a tool.
  @Test(arguments: ["byName", "target"])
  func aLibraryThatANonTestTargetUsesRunsGuiTest(_ form: String) throws {
    let dependency = form == "byName" ? byName("FxTestSupport") : targetDependency("FxTestSupport")
    let repo = try CIJobsRepo(
      targets: Self.helperTargets(extra: [target("FxTool", "executable", [dependency])]))

    expectJobs(try repo.run([Self.helperFile]), parts: prParts, gui: true)
  }

  @Test func aLibraryThatAProductListsRunsGuiTest() throws {
    let repo = try CIJobsRepo(
      targets: Self.helperTargets(),
      extraProducts: [["name": "FxKit", "targets": ["FxTestSupport"], "type": ["library": ["automatic"]]]])

    expectJobs(try repo.run([Self.helperFile]), parts: prParts, gui: true)
  }

  // MARK: gui-test

  @Test(
    arguments: [
      ("bin/test-gui", "#!/bin/bash\nls "), ("bin/lib/fx-gui-seed.sh", "cat "),
    ], [unitTestFile, integrationFile])
  func aTestFileRunsGuiTestWhenTheGuiScriptsNameIt(_ script: (path: String, text: String), _ path: String) throws {
    let repo = try CIJobsRepo(files: [script.path: "\(script.text)\(path)\n"])

    expectJobs(try repo.run([path]), parts: prParts, gui: true)
  }

  @Test(arguments: [
    "#!/bin/bash\nsource bin/lib/swift-testing.sh\nbuild_tests\n", "#!/bin/bash\nswift build --build-tests\n",
    "#!/bin/bash\nswift test --filter GUITests\n", "#!/bin/bash\nbin/lib/swiftpm test --filter GUITests\n",
  ])
  func aUnitTestFileRunsGuiTestWhenBinTestGuiBuildsTheTests(_ text: String) throws {
    let repo = try CIJobsRepo(files: ["bin/test-gui": text])

    expectFallback(try repo.run([unitTestFile]))
  }

  @Test func aUnitTestFileRunsGuiTestWhenBinTestGuiIsMissing() throws {
    let repo = try CIJobsRepo()
    try FileManager.default.removeItem(atPath: "\(repo.dir)/bin/test-gui")

    expectFallback(try repo.run([unitTestFile]))
  }

  // MARK: SB_CI_PARTS

  @Test(arguments: [nil, "", "0", "1", "2", "-1", "x", "1.5", "4x"] as [String?])
  func aMissingOrInvalidPartCountExitsTwo(_ parts: String?) throws {
    let repo = try CIJobsRepo()

    let run = try repo.run([appFile], parts: parts)

    #expect(run.result.status == 2, "\(run.result.stdout)\n\(run.result.stderr)")
    #expect(!run.result.stdout.contains("parts="), "\(run.result.stdout)")
  }

  @Test(arguments: [3, 4, 6], [coreFile, integrationFile, "bin/test"])
  func aPRRunsOnlyTheLastTwoOfAnyPartCount(_ count: Int, _ path: String) throws {
    let repo = try CIJobsRepo()

    expectJobs(
      try repo.run([path], parts: "\(count)"), parts: [count - 1, count], gui: path != integrationFile,
      fallback: path == "bin/test")
  }

  @Test(arguments: [3, 4, 6])
  func aFullRunRunsEveryPartOfAnyPartCount(_ count: Int) throws {
    let repo = try CIJobsRepo()

    expectJobs(try repo.run("full", [], parts: "\(count)"), parts: Array(1...count), gui: true)
  }

  // MARK: Output

  @Test func stdoutHoldsOnlyTheOutputLines() throws {
    let repo = try CIJobsRepo()

    let run = try repo.run([appFile, unitTestFile])

    let keys = run.result.stdout.split(separator: "\n").map { $0.split(separator: "=", maxSplits: 1).first ?? "" }
    #expect(keys == ["parts", "gui", "linux"], "\(run.result.stdout)")
  }

  @Test func stderrNamesEveryChangedPath() throws {
    let repo = try CIJobsRepo()
    let paths = [appFile, unitTestFile, integrationFile, readme]

    let run = try repo.run(paths)

    for path in paths { #expect(run.result.stderr.contains(path), "\(path): \(run.result.stderr)") }
  }

  /// A run with an unknown mode must not skip a job.
  @Test(arguments: ["", "ready", "PR"])
  func anUnknownModeDoesNotSkipAJob(_ mode: String) throws {
    let repo = try CIJobsRepo()

    let run = try repo.run(mode, [readme])

    #expect(run.result.status == 2, "\(run.result.stdout)\n\(run.result.stderr)")
  }
}
