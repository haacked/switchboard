import Foundation
import SwitchboardCore
import Testing

/// A temp folder with an empty home and a folder of stub executables that goes first on PATH. `Repos` removes it.
private class StubMachine {
  let repos: Repos
  var root: String { repos.root }
  var home: String { "\(root)/home" }
  var stubs: String { "\(root)/stubs" }
  var fallback: String { "\(root)/fallback" }
  /// check_prerequisites searches SB_TOOL_FOLDERS instead of PATH, so the stubs go there too. SB_TOOL_FOLDERS also
  /// keeps the check from finding the real tools in Homebrew's folders.
  var env: [String: String] {
    ["HOME": home, "PATH": "\(stubs):/usr/bin:/bin", "SB_TOOL_FOLDERS": "\(stubs):\(fallback)"]
  }

  init(tools: [String]) throws {
    repos = try Repos()
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: stubs, withIntermediateDirectories: true)
    try writeToolStubs(tools, in: stubs)
  }

  func stub(_ name: String, _ body: String = "exit 0") throws { try writeScript("\(stubs)/\(name)", body) }
}

/// Writes an executable bash script with `body` at `path`, and creates its folder.
func writeScript(_ path: String, _ body: String) throws {
  try FileManager.default.createDirectory(
    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
  try "#!/bin/bash\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
}

/// Writes a stub of each tool in `folder`, with a `gh` that is signed in, so check_prerequisites accepts them.
func writeToolStubs(_ tools: [String], in folder: String) throws {
  for tool in tools { try writeScript("\(folder)/\(tool)", tool == "gh" ? "echo token" : "exit 0") }
}

/// A new Mac with the Command Line Tools and a Switchboard repo to clone. The repo's bin/install and bin/start only
/// record that they ran in `<home>/calls`. bin/install also creates the app folder and reads stdin, the way a
/// build tool can.
private final class NewMachine: StubMachine {
  var source: String { "\(root)/source" }
  var checkout: String { "\(home)/dev/haacked/switchboard" }
  var app: String { "\(home)/Applications/Switchboard.app" }
  var cloned: Bool { FileManager.default.fileExists(atPath: checkout) }

  init() throws {
    try super.init(tools: [])
    try stub("xcode-select", "echo /Library/Developer/CommandLineTools")
    try Repos.create(source)
    try writeScript(
      "\(source)/bin/install",
      "cat >/dev/null\nmkdir -p \"$HOME/Applications/Switchboard.app\"\necho install >>\"$HOME/calls\"")
    try writeScript("\(source)/bin/start", "echo start >>\"$HOME/calls\"")
    try Repos.git(source, "add", ".")
    try Repos.commit(source, "bin")
  }

  /// Runs bin/bootstrap the way the one-liner does: bash reads the script from a pipe.
  func bootstrap(_ args: [String] = [], dir: String? = nil) throws -> CommandResult {
    let script = try Data(contentsOf: Instance.root.appendingPathComponent("bin/bootstrap"))
    var env = self.env
    env["SWITCHBOARD_REPO"] = source
    env["SWITCHBOARD_DIR"] = dir
    return try runCommand("/bin/bash", ["-s", "--"] + args, env: env, input: script, timeout: 60)
  }

  var calls: [String] {
    ((try? String(contentsOfFile: "\(home)/calls", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
  }
}

@Suite(.blocking(timeLimit: .seconds(60))) struct BootstrapTests {
  @Test func aNewMachineClonesInstallsAndOpens() throws {
    let machine = try NewMachine()

    let r = try machine.bootstrap()

    #expect(r.status == 0, "\(r.stderr)")
    #expect(try Repos.git(machine.checkout, "remote", "get-url", "origin") == machine.source)
    #expect(machine.calls == ["install", "start"])
  }

  @Test func switchboardDirSetsTheCheckoutFolder() throws {
    let machine = try NewMachine()
    let dir = "\(machine.root)/elsewhere/switchboard"

    let r = try machine.bootstrap(dir: dir)

    #expect(r.status == 0, "\(r.stderr)")
    #expect(FileManager.default.fileExists(atPath: "\(dir)/bin/install"))
    #expect(!machine.cloned)
  }

  @Test func anInstalledAppIsLeftAlone() throws {
    let machine = try NewMachine()
    try FileManager.default.createDirectory(atPath: machine.app, withIntermediateDirectories: true)

    let r = try machine.bootstrap()

    #expect(r.status == 0, "\(r.stderr)")
    #expect(r.stdout.contains("already installed"), "\(r.stdout)")
    #expect(r.stdout.contains("bin/update"), "\(r.stdout)")
    #expect(!machine.cloned)
    #expect(machine.calls.isEmpty)
  }

  @Test func anExistingCheckoutInstallsWithoutCloning() throws {
    let machine = try NewMachine()
    try Repos.git(machine.root, "clone", "-q", machine.source, machine.checkout)
    let marker = "\(machine.checkout)/local-change"
    FileManager.default.createFile(atPath: marker, contents: nil)

    let r = try machine.bootstrap()

    #expect(r.status == 0, "\(r.stderr)")
    #expect(FileManager.default.fileExists(atPath: marker))
    #expect(machine.calls == ["install", "start"])
  }

  @Test func aFolderThatIsNotACheckoutIsRefused() throws {
    let machine = try NewMachine()
    try FileManager.default.createDirectory(atPath: machine.checkout, withIntermediateDirectories: true)

    let r = try machine.bootstrap()

    #expect(r.status == 1)
    #expect(r.stderr.contains("isn't a Switchboard checkout"), "\(r.stderr)")
    #expect(r.stderr.contains("SWITCHBOARD_DIR"), "\(r.stderr)")
    #expect(machine.calls.isEmpty)
  }

  @Test func aGitRepoWithoutBinInstallIsRefused() throws {
    let machine = try NewMachine()
    try Repos.create(machine.checkout)

    let r = try machine.bootstrap()

    #expect(r.status == 1)
    #expect(r.stderr.contains("isn't a Switchboard checkout"), "\(r.stderr)")
    #expect(machine.calls.isEmpty)
  }

  @Test(arguments: [
    Named("missingCommandLineToolsAreRefusedBeforeCloning", ("xcode-select", "exit 2", "xcode-select --install")),
    Named("anotherSystemIsRefused", ("uname", "echo Linux", "macOS")),
  ])
  func aMachineThatCannotBuildIsRefusedBeforeCloning(_ c: Named<(String, String, String)>) throws {
    let (command, stub, refusal) = c.value
    let machine = try NewMachine()
    try machine.stub(command, stub)

    let r = try machine.bootstrap()

    #expect(r.status == 1)
    #expect(r.stderr.contains(refusal), "\(r.stderr)")
    #expect(!machine.cloned)
  }

  @Test func aFailedInstallDoesNotOpenTheApp() throws {
    let machine = try NewMachine()
    try writeScript("\(machine.source)/bin/install", "exit 3")
    try Repos.git(machine.source, "add", ".")
    try Repos.commit(machine.source, "fail")

    let r = try machine.bootstrap()

    #expect(r.status == 3)
    #expect(machine.calls.isEmpty)
  }

  @Test func anArgumentIsAUsageError() throws {
    let machine = try NewMachine()

    let r = try machine.bootstrap(["--update"])

    #expect(r.status == 2)
    #expect(r.stderr.contains("usage"), "\(r.stderr)")
    #expect(!machine.cloned)
  }
}

@Suite(.blocking(timeLimit: .seconds(60))) struct PrerequisiteTests {
  static let tools = ["tmux", "gh", "claude"]
  static var helper: String { Instance.root.appendingPathComponent("bin/lib/prerequisites.sh").path }

  private func check(
    _ machine: StubMachine, _ body: String = "check_prerequisites", env: [String: String]? = nil
  ) throws -> CommandResult {
    let script = "set -euo pipefail\nsource \(shellQuote(Self.helper))\n\(body)"
    return try runCommand("/bin/bash", ["-c", script], env: env ?? machine.env, timeout: 30)
  }

  private func writeConfig(_ machine: StubMachine, _ json: String) throws {
    try FileManager.default.createDirectory(atPath: "\(machine.home)/.sb", withIntermediateDirectories: true)
    try json.write(toFile: "\(machine.home)/.sb/config.json", atomically: true, encoding: .utf8)
  }

  @Test func everyToolPresentPassesQuietly() throws {
    let r = try check(try StubMachine(tools: Self.tools))

    #expect(r.status == 0, "\(r.stderr)")
    #expect(r.stderr == "")
  }

  @Test func everyMissingToolIsListed() throws {
    let r = try check(try StubMachine(tools: []))

    #expect(r.status == 1)
    #expect(r.stderr.contains("brew install tmux"), "\(r.stderr)")
    #expect(r.stderr.contains("brew install gh"), "\(r.stderr)")
  }

  @Test func aMissingClaudeOnlyWarns() throws {
    let r = try check(try StubMachine(tools: ["tmux", "gh"]))

    #expect(r.status == 0, "\(r.stderr)")
    #expect(r.stderr.contains("can't find claude"), "\(r.stderr)")
  }

  /// sbd reads every PR with the token from gh auth token, so a gh without one is refused.
  @Test func aSignedOutGhIsRefused() throws {
    let machine = try StubMachine(tools: ["tmux", "claude"])
    try machine.stub("gh", #"[ "$1 $2" = "auth token" ] && exit 1; echo token"#)

    let r = try check(machine, "check_prerequisites || echo \"refused passed=${SB_PREREQUISITES_PASSED:-}\"")

    #expect(r.stdout.contains("refused passed=\n"), "\(r.stdout)")
    #expect(r.stderr.contains("gh auth login"), "\(r.stderr)")
  }

  /// sbd trims the token and refuses a blank one.
  @Test(arguments: ["exit 0", #"printf ' \t\n'"#]) func aGhThatPrintsNoTokenIsRefused(gh: String) throws {
    let machine = try StubMachine(tools: ["tmux", "claude"])
    try machine.stub("gh", gh)

    let r = try check(machine)

    #expect(r.status == 1)
    #expect(r.stderr.contains("gh auth login"), "\(r.stderr)")
  }

  @Test func bashTracingDoesNotPrintTheToken() throws {
    let machine = try StubMachine(tools: ["tmux", "claude"])
    try machine.stub("gh", "echo secret-token-value")

    let r = try check(machine, "set -x\ncheck_prerequisites")

    #expect(r.status == 0, "\(r.stderr)")
    #expect(r.stderr.contains("auth token"), "the trace runs: \(r.stderr)")
    #expect(!r.stderr.contains("secret-token-value"), "\(r.stderr)")
  }

  /// The bin/update that an update starts from can be older than this check. Its check set SB_PREREQUISITES_CHECKED
  /// without the sign-in check, and the new bin/install still checks the sign-in.
  @Test func theMarkerOfAnOlderCheckDoesNotSkipTheSignInCheck() throws {
    let machine = try StubMachine(tools: ["tmux", "claude"])
    try machine.stub("gh", "exit 1")
    var env = machine.env
    env["SB_PREREQUISITES_CHECKED"] = "1"

    let r = try check(machine, env: env)

    #expect(r.status == 1)
    #expect(r.stderr.contains("gh auth login"), "\(r.stderr)")
  }

  /// sbd runs under launchd, whose environment lacks a token or a gh login that only this shell sets.
  @Test(arguments: ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GH_HOST", "GH_CONFIG_DIR", "XDG_CONFIG_HOME"])
  func aGhLoginThatOnlyThisShellsEnvironmentGivesIsRefused(variable: String) throws {
    let machine = try StubMachine(tools: ["tmux", "claude"])
    try machine.stub("gh", #"[ -n "$\#(variable)" ] && echo token"#)
    var env = machine.env
    env[variable] = "from-this-shell"

    let r = try check(machine, env: env)

    #expect(r.status == 1)
    #expect(r.stderr.contains("gh auth login"), "\(r.stderr)")
  }

  @Test func aToolOutsidePathInTheFoldersSbdSearchesPasses() throws {
    let machine = try StubMachine(tools: ["claude"])
    try writeScript("\(machine.fallback)/tmux", "exit 0")
    try writeScript("\(machine.fallback)/gh", "echo token")

    let r = try check(machine)

    #expect(r.status == 0, "\(r.stderr)")
    #expect(r.stderr == "")
  }

  /// sbd runs under launchd, whose PATH lacks the folders that this shell's PATH adds.
  @Test func aToolOnlyOnThisShellsPathIsRefused() throws {
    let machine = try StubMachine(tools: ["gh", "claude"])
    let elsewhere = "\(machine.root)/elsewhere"
    try writeScript("\(elsewhere)/tmux", "exit 0")
    var env = machine.env
    env["PATH"] = "\(elsewhere):\(env["PATH"] ?? "")"

    let r = try check(machine, env: env)

    #expect(r.status == 1)
    #expect(r.stderr.contains("brew install tmux"), "\(r.stderr)")
    #expect(r.stderr.contains("config.json"), "\(r.stderr)")
  }

  /// sbd runs the tools that config.json names, so a tool there passes even when PATH doesn't have it.
  @Test func theToolsThatConfigJsonNamesPass() throws {
    let machine = try StubMachine(tools: [])
    try writeToolStubs(Self.tools, in: "\(machine.home)/tools")
    try writeConfig(
      machine,
      #"{"tmux": "~/tools/tmux", "github": {"gh": "\#(machine.home)/tools/gh"}, "claude": "~/tools/claude"}"#)

    let r = try check(machine)

    #expect(r.status == 0, "\(r.stderr)")
    #expect(r.stderr == "")
  }

  @Test func aConfiguredToolThatIsMissingIsRefused() throws {
    let machine = try StubMachine(tools: Self.tools)
    try writeConfig(machine, #"{"tmux": "/nowhere/tmux"}"#)

    let r = try check(machine)

    #expect(r.status == 1)
    #expect(r.stderr.contains("/nowhere/tmux"), "\(r.stderr)")
  }

  /// bin/update runs the check and then runs bin/install, which checks in a child process.
  @Test func aChildProcessSkipsTheCheckAfterItPasses() throws {
    let machine = try StubMachine(tools: ["tmux", "claude"])
    try machine.stub("gh", "echo gh >>\"$HOME/gh-calls\"; echo token")
    let child = "bash -c \(shellQuote("source \(shellQuote(Self.helper)); check_prerequisites"))"

    let r = try check(machine, "check_prerequisites\n\(child)")

    #expect(r.status == 0, "\(r.stderr)")
    let calls = (try? String(contentsOfFile: "\(machine.home)/gh-calls", encoding: .utf8)) ?? ""
    #expect(calls == "gh\n")
  }

  /// The swift stub fails loudly, so bin/install fails with the wrong message if it skips the check. The osascript
  /// stub records each call, so bin/update fails the test if it asks about or quits the app before the check.
  @Test(arguments: ["bin/install", "bin/update"]) func aScriptChecksBeforeItBuildsOrQuitsTheApp(script: String) throws {
    try expectRefusedBeforeBuildOrQuit(
      try StubMachine(tools: ["gh", "claude"]), script: script, says: "brew install tmux")
  }

  @Test(arguments: ["bin/install", "bin/update"]) func aScriptRefusesASignedOutGh(script: String) throws {
    let machine = try StubMachine(tools: ["tmux", "claude"])
    try machine.stub("gh", "exit 1")
    try expectRefusedBeforeBuildOrQuit(machine, script: script, says: "gh auth login")
  }

  private func expectRefusedBeforeBuildOrQuit(_ machine: StubMachine, script: String, says: String) throws {
    try machine.stub("swift", "echo 'swift ran' >&2; exit 99")
    try machine.stub("osascript", "echo osascript >>\"$HOME/osascript-calls\"; echo false")

    let r = try runCommand(Instance.root.appendingPathComponent(script).path, [], env: machine.env, timeout: 30)

    #expect(r.status == 1)
    #expect(r.stderr.contains(says), "\(r.stderr)")
    #expect(!r.stderr.contains("swift ran"), "\(r.stderr)")
    #expect(!FileManager.default.fileExists(atPath: "\(machine.home)/osascript-calls"))
  }
}
