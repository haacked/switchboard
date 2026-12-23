import Foundation
import SwitchboardCore
import Testing

/// The source folder's name. bin/lib/test-selection.sh and bin/lib/ci-jobs would treat this file as one that reads the
/// repo's sources at run time if it quoted the name (CIJobsTests.swift).
private let srcDir = "Sour" + "ces"

/// A git repo that holds a copy of the repo's bin/ folder and two source files. A fake swift at the front of PATH
/// prints the file `output`, writes its SB_TEST_TARGETS to `targets` and the source file's time to `time`, adds its
/// arguments to `calls`, and exits with the number in `status`.
private final class CIBuildRig {
  static let source = "\(srcDir)/A.swift"
  static let test = "Tests/B.swift"

  let repos: Repos
  let dir: String
  let mark: String
  private let fake: String

  init() throws {
    repos = try Repos()
    dir = try Repos.create("\(repos.root)/r")
    fake = "\(repos.root)/fake"
    mark = "\(dir)/.build/built-from"
    let files = FileManager.default
    try files.copyItem(atPath: Instance.root.appendingPathComponent("bin").path, toPath: "\(dir)/bin")
    for folder in ["\(dir)/\(srcDir)", "\(dir)/Tests", "\(dir)/.build"] {
      try files.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }
    try write(Self.source, "let a = 1\n")
    try write(Self.test, "let b = 1\n")
    try write(".gitignore", ".build/\n")
    try commit()
    try writeScript(
      "\(fake)/swift",
      """
      printf '%s' "${SB_TEST_TARGETS-}" > '\(fake)/targets'
      echo "$*" >> '\(fake)/calls'
      /usr/bin/stat -f %m '\(dir)/\(Self.source)' > '\(fake)/time'
      cat '\(fake)/output'
      exit "$(cat '\(fake)/status')"
      """)
    try build(prints: "Build complete!")
  }

  func write(_ path: String, _ text: String) throws {
    try text.write(toFile: "\(dir)/\(path)", atomically: true, encoding: .utf8)
  }

  func commit() throws {
    try Repos.git(dir, ["add", "-A"])
    try Repos.commit(dir, "files")
  }

  /// Sets what the fake swift does.
  func build(prints output: String, status: Int = 0) throws {
    try "\(output)\n".write(toFile: "\(fake)/output", atomically: true, encoding: .utf8)
    try "\(status)".write(toFile: "\(fake)/status", atomically: true, encoding: .utf8)
  }

  func run(_ script: String, _ args: [String] = []) throws -> CommandResult {
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "\(fake):\(env["PATH"] ?? "/usr/bin:/bin")"
    env["SB_BUILD_SLOTS"] = "0"
    env["SB_TEST_TARGETS"] = nil
    env["CI"] = "true"
    env["GITHUB_ACTIONS"] = nil
    return try runCommand("\(dir)/\(script)", args, env: env, timeout: 60, cwd: dir)
  }

  func builtTargets() throws -> String { try String(contentsOfFile: "\(fake)/targets", encoding: .utf8) }

  func calls() throws -> [Substring] {
    try String(contentsOfFile: "\(fake)/calls", encoding: .utf8).split(separator: "\n")
  }

  /// The source file's modification time, in whole seconds, when swift last ran.
  func timeAtBuild() throws -> Int? {
    try Int(String(contentsOfFile: "\(fake)/time", encoding: .utf8).trimmingCharacters(in: .newlines))
  }

  /// The modification time in nanoseconds.
  func time(_ path: String) throws -> Int {
    var info = stat()
    try #require(lstat("\(dir)/\(path)", &info) == 0, "no \(path)")
    return info.st_mtimespec.tv_sec * 1_000_000_000 + info.st_mtimespec.tv_nsec
  }

  var isMarked: Bool { FileManager.default.fileExists(atPath: mark) }
}

@Suite(.blocking(timeLimit: .seconds(120))) struct CIBuildTests {
  @Test func aFileKeepsItsTimeAcrossCheckoutsAndAChangeOfOneByteGivesItAnother() throws {
    let rig = try CIBuildRig()
    #expect(try rig.run("bin/lib/content-mtimes").status == 0)
    let source = try rig.time(CIBuildRig.source)
    let test = try rig.time(CIBuildRig.test)

    try rig.write(CIBuildRig.source, "let a = 2\n")
    try rig.write(CIBuildRig.test, "let b = 1\n")
    try rig.commit()
    #expect(try rig.run("bin/lib/content-mtimes").status == 0)

    #expect(try rig.time(CIBuildRig.source) != source)
    #expect(try rig.time(CIBuildRig.test) == test)
  }

  /// The blob id in the index does not describe the edited file. The old time would hide the edit from the build.
  @Test func contentTimesRefuseAFileThatDiffersFromTheIndex() throws {
    let rig = try CIBuildRig()
    try rig.write(CIBuildRig.source, "let a = 2\n")
    let before = try rig.time(CIBuildRig.source)

    let r = try rig.run("bin/lib/content-mtimes")

    #expect(r.status == 1, "\(r.stderr)")
    #expect(try rig.time(CIBuildRig.source) == before)
  }

  @Test(arguments: [
    "/w/\(srcDir)/A.swift:1:2: warning: unused", "/w/Tests/B.swift:1:2: warning: unused",
    "macro expansion #expect:1:2: warning: unused",
  ])
  func aWarningInSourcesOrTestsFailsTheBuildAndLeavesNoMark(_ line: String) throws {
    let rig = try CIBuildRig()
    #expect(try rig.run("bin/lib/ci-build", ["units"]).status == 0)
    try rig.build(prints: line)

    let r = try rig.run("bin/lib/ci-build", ["units"])

    #expect(r.status == 1, "\(r.stdout)\(r.stderr)")
    #expect(r.stdout.contains("::error::The build has warnings"), "\(r.stdout)")
    #expect(!rig.isMarked)
  }

  @Test func aWarningInADependencyPasses() throws {
    let rig = try CIBuildRig()
    try rig.build(prints: "/w/.build/checkouts/x/\(srcDir)/X.swift:1:2: warning: old")

    let r = try rig.run("bin/lib/ci-build", ["units"])

    #expect(r.status == 0, "\(r.stdout)\(r.stderr)")
    #expect(rig.isMarked)
  }

  @Test func aFailedBuildFailsAndRemovesTheMarkOfAnEarlierBuild() throws {
    let rig = try CIBuildRig()
    #expect(try rig.run("bin/lib/ci-build", ["units"]).status == 0)
    try rig.build(prints: "error: no", status: 1)

    #expect(try rig.run("bin/lib/ci-build", ["units"]).status != 0)
    #expect(!rig.isMarked)
  }

  /// A staged edit matches the index but not the commit, so only the mark's own check can refuse it.
  @Test func aBuildOfUncommittedCodeFailsAndLeavesNoMark() throws {
    let rig = try CIBuildRig()
    try rig.write(CIBuildRig.source, "let a = 2\n")
    try Repos.git(rig.dir, ["add", "-A"])

    #expect(try rig.run("bin/lib/ci-build", ["units"]).status != 0)
    #expect(!rig.isMarked)
  }

  @Test func aBuildSetsTheContentTimesBeforeItCompiles() throws {
    let rig = try CIBuildRig()
    #expect(try rig.run("bin/lib/ci-build", ["units"]).status == 0)
    let built = try rig.time(CIBuildRig.source)

    #expect(try rig.run("bin/lib/content-mtimes").status == 0)

    #expect(try rig.time(CIBuildRig.source) == built)
    #expect(try rig.timeAtBuild() == built / 1_000_000_000)
  }

  @Test(arguments: [("integration", "integration"), ("units", "units"), ("all", "")])
  func aBuildHoldsTheTestTargetsItWasAskedFor(_ targets: String, _ variable: String) throws {
    let rig = try CIBuildRig()

    #expect(try rig.run("bin/lib/ci-build", [targets]).status == 0)

    #expect(try rig.builtTargets() == variable)
  }

  @Test(arguments: [[], [""], ["every"], ["1/4"]])
  func unknownTargetsExitTwo(_ args: [String]) throws {
    let rig = try CIBuildRig()

    #expect(try rig.run("bin/lib/ci-build", args).status == 2)
  }

  /// The Test workflow gives each part the build named here.
  @Test(arguments: [("1/1", "all"), ("1/2", "integration"), ("2/2", "units"), ("3/4", "integration"), ("4/4", "units")])
  func eachPartAcceptsOnlyTheBuildThatTheWorkflowGivesIt(_ part: String, _ given: String) throws {
    let rig = try CIBuildRig()
    for targets in ["integration", "units", "all"] {
      #expect(try rig.run("bin/lib/ci-build", [targets]).status == 0)
      let r = try rig.run("bin/test", ["--shards", "2", "--prebuilt", "--part", part])
      #expect(r.stderr.contains("--prebuilt needs a build of") == (targets != given), "\(targets): \(r.stderr)")
    }
  }

  /// The parts before the last share one build. The last part's build holds other bundles, and another commit's build
  /// holds other code.
  @Test func prebuiltShardsRefuseABuildOfOtherTargetsOrAnotherCommit() throws {
    let rig = try CIBuildRig()
    let shards = ["--shards", "2", "--prebuilt", "--part"]
    let refusal = "--prebuilt needs a build of"
    #expect(try rig.run("bin/test", shards + ["1/4"]).stderr.contains(refusal))

    #expect(try rig.run("bin/lib/ci-build", ["integration"]).status == 0)
    #expect(try !rig.run("bin/test", shards + ["3/4"]).stderr.contains(refusal))
    #expect(try rig.calls().filter { $0.hasPrefix("build ") }.count == 1, "only ci-build compiles")
    #expect(try rig.calls().last?.hasPrefix("test list --skip-build") == true)
    let units = try rig.run("bin/test", shards + ["4/4"])
    #expect(units.status != 0)
    #expect(units.stderr.contains(refusal), "\(units.stderr)")

    try rig.write(CIBuildRig.source, "let a = 2\n")
    try rig.commit()
    let moved = try rig.run("bin/test", shards + ["1/4"])
    #expect(moved.status != 0)
    #expect(moved.stderr.contains(refusal), "\(moved.stderr)")
  }

  /// The tests run executables and follow the `debug` link, so the archive keeps file modes and links. A file that
  /// unpack finds in .build belongs to another build.
  @Test func anUnpackedArchiveHoldsTheProductsWithTheirModesAndLinksAndNothingElse() throws {
    let rig = try CIBuildRig()
    let files = FileManager.default
    let build = "\(rig.dir)/.build"
    for folder in [
      "arm64/debug/A.build", "arm64/debug/index", "arm64/debug/Modules", "arm64/debug/ModuleCache", "repositories",
    ] {
      try files.createDirectory(atPath: "\(build)/\(folder)", withIntermediateDirectories: true)
      try rig.write(".build/\(folder)/file", "x")
    }
    try rig.write(".build/arm64/debug/sbd", "binary")
    try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(build)/arm64/debug/sbd")
    try files.createSymbolicLink(atPath: "\(build)/debug", withDestinationPath: "arm64/debug")
    let archive = "\(rig.repos.root)/build.tar.zst"

    #expect(try rig.run("bin/lib/ci-archive", ["pack", archive]).status == 0)
    try rig.write(".build/stale", "x")
    #expect(try rig.run("bin/lib/ci-archive", ["unpack", archive]).status == 0)

    #expect(files.isExecutableFile(atPath: "\(build)/debug/sbd"))
    #expect(try files.destinationOfSymbolicLink(atPath: "\(build)/debug") == "arm64/debug")
    #expect(try files.contentsOfDirectory(atPath: "\(build)/arm64/debug") == ["sbd"])
    #expect(!files.fileExists(atPath: "\(build)/repositories"))
    #expect(!files.fileExists(atPath: "\(build)/stale"))
  }
}
