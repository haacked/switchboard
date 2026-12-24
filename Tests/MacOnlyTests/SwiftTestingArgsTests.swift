import Foundation
import SwitchboardCore
import Testing

private struct Layout: Sendable, CustomTestStringConvertible {
  var name: String
  var folders: [String] = []
  var files: [String] = []
  var expected: [FakeDeveloperDir.Flag] = []

  var testDescription: String { name }
}

/// Runs a bash script that sources bin/lib/swift-testing.sh.
/// `developerDir` sets DEVELOPER_DIR, and nil removes it from the environment.
/// `pathPrefix` puts a folder at the front of PATH.
private func runHelper(
  _ body: String, developerDir: String?, errexit: Bool = true, pathPrefix: String? = nil
) throws -> CommandResult {
  let helper = Instance.root.appendingPathComponent("bin/lib/swift-testing.sh").path
  var env = ProcessInfo.processInfo.environment
  env["DEVELOPER_DIR"] = developerDir
  if let pathPrefix { env["PATH"] = "\(pathPrefix):\(env["PATH"] ?? "/usr/bin:/bin")" }
  let options = errexit ? "set -euo pipefail" : "set -uo pipefail"
  return try runCommand(
    "/bin/bash", ["-c", "\(options)\nsource \(shellQuote(helper))\n\(body)"], env: env, timeout: 30)
}

/// The `args` array that sourcing the helper sets, one element per line. The
/// script fails when `args` is not an array, so an unset `args` can't pass
/// as an empty one.
private func sourcedArgs(
  developerDir: String?, pathPrefix: String? = nil
) throws -> (result: CommandResult, args: [String]) {
  let body = """
    [[ "$(declare -p args 2>/dev/null)" == "declare -a"* ]] || { echo "args is not an array" >&2; exit 3; }
    printf "%s\\n" ${args[@]+"${args[@]}"}
    """
  let r = try runHelper(body, developerDir: developerDir, pathPrefix: pathPrefix)
  return (r, r.stdout.split(separator: "\n").map(String.init))
}

/// Runs `call` without `set -e`, so only an `exit` in `require_swift_testing`
/// stops the line after it. It checks first that sourcing defined the
/// function, so a missing helper or function can't pass as a refusal.
private func requireSwiftTesting(developerDir: String, call: String) throws -> CommandResult {
  let body = """
    declare -F require_swift_testing >/dev/null || { echo "require_swift_testing is not defined" >&2; exit 3; }
    echo sourced
    \(call)
    echo after
    """
  return try runHelper(body, developerDir: developerDir, errexit: false)
}

/// A Testing binary at `framework`/Testing whose bytes hold the width
/// variable's name when `readsWidth` is true. Testing.framework links its
/// binary from Versions/Current. `symlink` puts the file there and links it.
private struct TestingBinary: Sendable, CustomTestStringConvertible {
  var framework: String
  var readsWidth: Bool
  var symlink = false

  var testDescription: String {
    let kind = framework == FakeDeveloperDir.cltFramework ? "Command Line Tools" : "Xcode"
    return "\(kind)\(symlink ? ", linked" : ""), \(readsWidth ? "reads" : "ignores")"
  }

  func write(in dev: FakeDeveloperDir) throws {
    let fm = FileManager.default
    let dir = "\(dev.path)/\(framework)"
    let target = symlink ? "\(dir)/Versions/A/Testing" : "\(dir)/Testing"
    try fm.createDirectory(
      atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    let marker = readsWidth ? "SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH" : "SWT_EXIT_TEST_ID"
    var bytes = Data([0xCF, 0xFA, 0xED, 0xFE, 0x00])
    bytes.append(Data(marker.utf8))
    bytes.append(0x00)
    try bytes.write(to: URL(fileURLWithPath: target))
    if symlink {
      try fm.createSymbolicLink(atPath: "\(dir)/Versions/Current", withDestinationPath: "A")
      try fm.createSymbolicLink(atPath: "\(dir)/Testing", withDestinationPath: "Versions/Current/Testing")
    }
  }
}

/// Runs `warn_if_tests_start_at_once`. The script first checks that sourcing
/// defined it, so a missing function can't pass as silence.
private func widthWarning(developerDir: String?) throws -> CommandResult {
  let body = """
    declare -F warn_if_tests_start_at_once >/dev/null || { echo "warn_if_tests_start_at_once is not defined" >&2; exit 3; }
    warn_if_tests_start_at_once
    echo after
    """
  return try runHelper(body, developerDir: developerDir)
}

@Suite(.blocking(timeLimit: .seconds(60))) struct SwiftTestingArgsTests {
  @Test(arguments: [
    Layout(
      name: "Command Line Tools", folders: [FakeDeveloperDir.plugins, FakeDeveloperDir.cltFramework],
      files: [FakeDeveloperDir.interopDylib], expected: [.plugin, .framework, .dylib]),
    Layout(name: "plugins only", folders: [FakeDeveloperDir.plugins], expected: [.plugin]),
    Layout(name: "plugins path is a file", files: [FakeDeveloperDir.plugins]),
    Layout(name: "framework only", folders: [FakeDeveloperDir.cltFramework], expected: [.framework]),
    Layout(name: "framework is a file", files: [FakeDeveloperDir.cltFramework], expected: [.framework]),
    Layout(name: "Frameworks folder without Testing", folders: [FakeDeveloperDir.frameworks]),
    Layout(name: "dylib only", files: [FakeDeveloperDir.interopDylib], expected: [.dylib]),
    Layout(
      name: "plugins and dylib", folders: [FakeDeveloperDir.plugins], files: [FakeDeveloperDir.interopDylib],
      expected: [.plugin, .dylib]),
    Layout(name: "Xcode", folders: [FakeDeveloperDir.xcodeFramework]),
    Layout(name: "empty"),
  ])
  fileprivate func argsHoldTheFlagsForEachFileTheLayoutHas(_ layout: Layout) throws {
    let dev = try FakeDeveloperDir(folders: layout.folders, files: layout.files)

    let (r, args) = try sourcedArgs(developerDir: dev.path)

    #expect(r.status == 0, "\(r.stderr)")
    #expect(r.stderr == "")
    #expect(args == layout.expected.flatMap(dev.flags))
  }

  /// A stub xcode-select on PATH prints the fake folder, so the test does not
  /// depend on which developer folder the host has selected.
  @Test func unsetDeveloperDirUsesTheFolderXcodeSelectPrints() throws {
    let dev = try FakeDeveloperDir(
      folders: [FakeDeveloperDir.plugins, FakeDeveloperDir.cltFramework], files: [FakeDeveloperDir.interopDylib])
    let bin = "\(dev.root)/bin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    let stub = "#!/bin/sh\nprintf '%s\\n' \(shellQuote(dev.path))\n"
    try #require(
      FileManager.default.createFile(
        atPath: "\(bin)/xcode-select", contents: Data(stub.utf8), attributes: [.posixPermissions: 0o755]))

    let (r, args) = try sourcedArgs(developerDir: nil, pathPrefix: bin)

    #expect(r.status == 0, "\(r.stderr)")
    #expect(args == [FakeDeveloperDir.Flag.plugin, .framework, .dylib].flatMap(dev.flags))
  }

  /// Each layout lacks both Testing.framework paths, though some hold the other
  /// files. The caller ignores the status, so only an `exit` stops the script.
  @Test(arguments: [
    [],
    [FakeDeveloperDir.plugins],
    [FakeDeveloperDir.frameworks],
    [FakeDeveloperDir.plugins, FakeDeveloperDir.interopDylib],
    ["Platforms/MacOSX.platform/Developer/Library/Frameworks"],
    ["Platforms/iPhoneOS.platform/Developer/Library/Frameworks/Testing.framework"],
  ])
  func requireExitsWithoutEitherTestingFramework(_ folders: [String]) throws {
    let dev = try FakeDeveloperDir(folders: folders)

    let r = try requireSwiftTesting(developerDir: dev.path, call: "require_swift_testing || true")

    #expect(r.stdout == "sourced\n", "\(r.stderr)")
    #expect(r.status != 0)
  }

  @Test func requireNamesTheToolchainsAndTheFolderItLookedIn() throws {
    let dev = try FakeDeveloperDir()

    let r = try requireSwiftTesting(developerDir: dev.path, call: "require_swift_testing")

    #expect(r.stderr.contains("Xcode"), "\(r.stderr)")
    #expect(r.stderr.contains("Command Line Tools"), "\(r.stderr)")
    #expect(r.stderr.contains(dev.path), "\(r.stderr)")
  }

  /// The last case names an Xcode app rather than its Contents/Developer
  /// folder in DEVELOPER_DIR. xcode-select and swift accept both forms.
  @Test(arguments: [
    FakeDeveloperDir.cltFramework, FakeDeveloperDir.xcodeFramework,
    "Contents/Developer/\(FakeDeveloperDir.xcodeFramework)",
  ])
  func requireReturnsZeroAndPrintsNothingWithATestingFramework(_ framework: String) throws {
    let dev = try FakeDeveloperDir(folders: [framework])

    let r = try requireSwiftTesting(developerDir: dev.path, call: "require_swift_testing || exit 4")

    #expect(r.status == 0, "\(r.stderr)")
    #expect(r.stdout == "sourced\nafter\n")
    #expect(r.stderr == "")
  }

  /// The binary that ignores the width is the one in Xcode 26.0, Swift 6.2.
  @Test(arguments: [
    TestingBinary(framework: FakeDeveloperDir.xcodeFramework, readsWidth: false),
    TestingBinary(framework: FakeDeveloperDir.xcodeFramework, readsWidth: true),
    TestingBinary(framework: FakeDeveloperDir.xcodeFramework, readsWidth: false, symlink: true),
    TestingBinary(framework: FakeDeveloperDir.xcodeFramework, readsWidth: true, symlink: true),
    TestingBinary(framework: FakeDeveloperDir.cltFramework, readsWidth: false),
    TestingBinary(framework: FakeDeveloperDir.cltFramework, readsWidth: true),
  ])
  fileprivate func warnsOnlyWhenTheTestingBinaryIgnoresTheWidth(_ binary: TestingBinary) throws {
    let dev = try FakeDeveloperDir()
    try binary.write(in: dev)

    let r = try widthWarning(developerDir: dev.path)

    #expect(r.status == 0, "\(r.stderr)")
    #expect(r.stdout == "after\n")
    if binary.readsWidth {
      #expect(r.stderr == "", "\(r.stderr)")
    } else {
      #expect(r.stderr.contains("starts every test at once"), "\(r.stderr)")
      #expect(r.stderr.contains(dev.path), "\(r.stderr)")
      #expect(r.stderr.contains("Swift 6.3"), "\(r.stderr)")
    }
  }

  /// A framework folder without a binary gives the check nothing to read.
  @Test(arguments: [[], [FakeDeveloperDir.xcodeFramework], [FakeDeveloperDir.cltFramework]])
  func saysNothingWithoutATestingBinary(_ folders: [String]) throws {
    let dev = try FakeDeveloperDir(folders: folders)

    let r = try widthWarning(developerDir: dev.path)

    #expect(r.status == 0, "\(r.stderr)")
    #expect(r.stdout == "after\n")
    #expect(r.stderr == "", "\(r.stderr)")
  }

  #if compiler(>=6.3)
    /// The fakes above hold the exact name the check looks for. This test
    /// checks the real Swift Testing that built the tests, which reads the
    /// width from Swift 6.3.
    @Test func saysNothingForTheToolchainThatBuiltTheTests() throws {
      let r = try widthWarning(developerDir: ProcessInfo.processInfo.environment["DEVELOPER_DIR"])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(r.stdout == "after\n")
      #expect(r.stderr == "", "\(r.stderr)")
    }
  #endif
}

/// Runs build_tests_without_warnings with a build that prints `output` and exits with `status`.
private func buildWithoutWarnings(_ output: String, status: Int = 0) throws -> CommandResult {
  let repos = try Repos()
  return try withExtendedLifetime(repos) {
    try runHelper(
      """
      build_tests() { [ "$NO_COLOR" = 1 ] || return 64; echo \(shellQuote(output)); return \(status); }
      build_tests_without_warnings \(shellQuote("\(repos.root)/build.log"))
      """, developerDir: nil)
  }
}

@Suite(.blocking(timeLimit: .seconds(60))) struct BuildWarningTests {
  @Test(arguments: [
    "Build complete!", "/r/.build/checkouts/x/Sources/X/A.swift:1:2: warning: old", "warning: a tool's own warning",
  ])
  func aBuildWithoutItsOwnWarningsPasses(_ output: String) throws {
    let result = try buildWithoutWarnings(output)

    #expect(result.status == 0, "\(result.stdout)\(result.stderr)")
  }

  @Test(arguments: [
    "/r/Sources/X/A.swift:1:2: warning: unused", "/r/Tests/XTests/A.swift:10:20: warning: unused",
    "macro expansion @Test:1:2: warning: unused",
  ])
  func aWarningInSourcesOrTestsFails(_ output: String) throws {
    let result = try buildWithoutWarnings(output)

    #expect(result.status == 1, "\(result.stdout)\(result.stderr)")
    #expect(result.stdout.contains("::error::"), "\(result.stdout)")
  }

  @Test func aFailedBuildFails() throws {
    #expect(try buildWithoutWarnings("error: no", status: 1).status == 1)
  }
}
