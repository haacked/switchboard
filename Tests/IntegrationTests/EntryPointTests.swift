import Foundation
import SwitchboardCore
import Testing

@Suite(.blocking(timeLimit: .seconds(120))) struct EntryPointTests {
  /// A launchctl stand-in that records its calls and prints `stderr`. Bootstrap exits with `status`, and
  /// commands other than print and bootstrap exit 0. With `startingSbdAfter`, bootstrap also starts sbd on
  /// the home in `dir` after that many seconds, as launchd starts an sbd that loads its sessions before it answers.
  /// Its first `loadedFor` prints of sbd's label exit with `loadedExit`, and later ones report the service gone.
  /// A print of another label always reports it gone. Like launchd, bootstrap fails with error 5 until a print of
  /// sbd's label has reported the service gone.
  private func fakeLaunchctl(
    in dir: String, status: Int = 0, stderr: String = "", startingSbdAfter delay: Int? = nil, loadedFor: Int = 0,
    loadedExit: Int = 0
  ) throws -> String {
    let path = "\(dir)/launchctl"
    let start = delay.map {
      "(sleep \($0); exec \(shellQuote("\(Instance.bin)/sbd")) --home \(shellQuote(dir))) </dev/null >>\(shellQuote("\(dir)/sbd.log")) 2>&1 &\n"
    }
    let prints = shellQuote("\(dir)/launchctl.prints")
    let gone = shellQuote("\(dir)/launchctl.gone")
    let script =
      "#!/bin/sh\necho \"$@\" >>\"\(dir)/launchctl.log\"\n"
      + (stderr.isEmpty ? "" : "echo \(shellQuote(stderr)) >&2\n")
      + "n=$(cat \(prints) 2>/dev/null || echo 0)\n"
      + "case \"$1\" in\n"
      + "print) [ \"$2\" = gui/\(getuid())/com.haacked.switchboard.sbd ] || exit 113\n"
      + "  echo $((n + 1)) >\(prints); [ \"$n\" -lt \(loadedFor) ] && exit \(loadedExit); touch \(gone); exit 113;;\n"
      + "bootstrap) [ -e \(gone) ] || { echo 'Bootstrap failed: 5: Input/output error' >&2; exit 5; }\n"
      + "  \(start ?? "")exit \(status);;\n"
      + "*) exit 0;;\nesac\n"
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    chmod(path, 0o755)
    return path
  }

  private func scratch() throws -> String {
    var template = Array("/tmp/sbe.XXXXXX".utf8CString)
    guard let dir = mkdtemp(&template) else { throw TestError(description: "mkdtemp failed") }
    return String(cString: dir)
  }

  @Test func sbdRefusesToStartWithoutItsPromptFiles() throws {
    let empty = try scratch()
    defer { try? FileManager.default.removeItem(atPath: empty) }
    let sbd = "\(Instance.bin)/sbd"

    let broken = try runCommand(
      sbd, ["--check-prompts"], env: ["SB_PROMPTS_DIR": empty], input: Data(), timeout: 30, cwd: empty)
    let found = try runCommand(
      sbd, ["--check-prompts", "--home", empty], env: [:], input: Data(), timeout: 30, cwd: empty)

    #expect(broken.status == 1 && broken.stderr.contains("can't read prompt \(empty)/"), "\(broken.stderr)")
    #expect(found.status == 0 && found.stdout.contains("prompts ok"), "\(found.stderr)")
  }

  @Test func checkPromptsReportsABadOverrideAndAStrayFile() throws {
    let home = try scratch()
    defer { try? FileManager.default.removeItem(atPath: home) }
    let prompts = "\(home)/prompts"
    try write("Judge {{thread}}.\n", to: "\(prompts)/review-evaluate.md")
    try write("Hi.\n", to: "\(prompts)/operator.md")

    let r = try runCommand(
      "\(Instance.bin)/sbd", ["--home", home, "--check-prompts"], env: [:], input: Data(), timeout: 30, cwd: home)

    #expect(r.status == 1, "\(r.stdout)\(r.stderr)")
    #expect(r.stderr.contains("\(prompts)/review-evaluate.md") && r.stderr.contains("{{thread}}"), "\(r.stderr)")
    #expect(r.stderr.contains("\(prompts)/operator.md"), "\(r.stderr)")
    #expect(!r.stdout.contains("prompts ok"), "\(r.stdout)")
  }

  @Test func serviceInstallCreatesTheLaunchAgentsFolder() throws {
    let sbd = try Instance()
    let fakeHome = sbd.home.path
    let launchctl = try fakeLaunchctl(in: fakeHome)
    let agents = "\(fakeHome)/Library/LaunchAgents"
    let r = try sbd.run(["service", "install"], env: ["SB_LAUNCH_AGENTS": agents, "SB_LAUNCHCTL": launchctl])
    #expect(r.status == 0, "\(r.stderr)")
    #expect(!r.stdout.contains("waiting for sbd"), "\(r.stdout)")
    let plist = "\(agents)/com.haacked.switchboard.sbd.plist"
    #expect(FileManager.default.fileExists(atPath: plist))
    let log = try String(contentsOfFile: "\(fakeHome)/launchctl.log", encoding: .utf8)
    #expect(log.contains("bootstrap gui/\(getuid()) \(plist)"))
  }

  @Test func serviceInstallShowsLaunchctlsOutputWhenBootstrapFails() throws {
    let sbd = try Instance()
    let fakeHome = sbd.home.path
    let launchctl = try fakeLaunchctl(in: fakeHome, status: 5, stderr: "Bootstrap failed: 5: Input/output error")
    let r = try sbd.run(
      ["service", "install"], env: ["SB_LAUNCH_AGENTS": "\(fakeHome)/Library/LaunchAgents", "SB_LAUNCHCTL": launchctl])
    #expect(r.status == 1)
    #expect(r.stderr.contains("launchctl bootstrap failed"))
    #expect(r.stderr.contains("Bootstrap failed: 5: Input/output error"))
  }

  /// bootout returns before the old sbd exits. launchd keeps the service loaded until the process exits.
  @Test func serviceInstallWaitsForTheOldSbdToUnload() throws {
    let sbd = try Instance()
    let fakeHome = sbd.home.path
    let launchctl = try fakeLaunchctl(in: fakeHome, loadedFor: 3)
    let r = try sbd.run(
      ["service", "install"], env: ["SB_LAUNCH_AGENTS": "\(fakeHome)/Library/LaunchAgents", "SB_LAUNCHCTL": launchctl])
    #expect(r.status == 0, "\(r.stderr)")
    let log = try String(contentsOfFile: "\(fakeHome)/launchctl.log", encoding: .utf8)
    let commands = log.split(separator: "\n").map { $0.split(separator: " ").first.map(String.init) ?? "" }
    #expect(commands == ["bootout", "print", "print", "print", "print", "bootstrap"], "\(log)")
  }

  @Test func serviceInstallKeepsWaitingWhenPrintFailsForAnotherReason() throws {
    let sbd = try Instance()
    let fakeHome = sbd.home.path
    let launchctl = try fakeLaunchctl(in: fakeHome, loadedFor: 3, loadedExit: 1)
    let r = try sbd.run(
      ["service", "install"], env: ["SB_LAUNCH_AGENTS": "\(fakeHome)/Library/LaunchAgents", "SB_LAUNCHCTL": launchctl])
    #expect(r.status == 0, "\(r.stderr)")
    let log = try String(contentsOfFile: "\(fakeHome)/launchctl.log", encoding: .utf8)
    #expect(log.split(separator: "\n").filter { $0.hasPrefix("print ") }.count == 4, "\(log)")
  }

  @Test(.needsMacOS("launchd, without which sb service refuses at once"))
  func serviceInstallKeepsWaitingWhenPrintCannotRun() throws {
    let sbd = try Instance()
    let fakeHome = sbd.home.path
    let started = Date()
    let r = try sbd.run(
      ["service", "install"],
      env: [
        "SB_LAUNCH_AGENTS": "\(fakeHome)/Library/LaunchAgents", "SB_LAUNCHCTL": "\(fakeHome)/no-launchctl",
        "SB_SERVICE_STOP_WAIT": "1",
      ])
    let elapsed = Date().timeIntervalSince(started)
    #expect(r.status == 1, "\(r.stdout)")
    #expect(r.stderr.contains("can't run \(fakeHome)/no-launchctl"), "\(r.stderr)")
    #expect(elapsed >= 1 && elapsed < 20, "\(elapsed)")
  }

  @Test func serviceInstallStopsWaitingForAnOldSbdThatStaysLoaded() throws {
    let sbd = try Instance()
    let fakeHome = sbd.home.path
    let launchctl = try fakeLaunchctl(in: fakeHome, loadedFor: 1_000_000)
    let started = Date()
    let r = try sbd.run(
      ["service", "install"],
      env: [
        "SB_LAUNCH_AGENTS": "\(fakeHome)/Library/LaunchAgents", "SB_LAUNCHCTL": launchctl, "SB_SERVICE_STOP_WAIT": "1",
      ])
    #expect(r.status == 1, "\(r.stdout)")
    #expect(r.stderr.contains("launchctl bootstrap failed: Bootstrap failed: 5: Input/output error"), "\(r.stderr)")
    let elapsed = Date().timeIntervalSince(started)
    #expect(elapsed >= 1 && elapsed < 20, "\(elapsed)")
    let log = try String(contentsOfFile: "\(fakeHome)/launchctl.log", encoding: .utf8)
    #expect(log.split(separator: "\n").filter { $0.hasPrefix("print ") }.count > 1, "\(log)")
  }

  /// The first start after an update replays every event before sbd opens its socket. That can take longer
  /// than 5 s.
  @Test func serviceInstallWaitsForAnSbdThatAnswersLate() throws {
    let sbd = try Instance(startingSbd: false)
    let fakeHome = sbd.home.path
    let launchctl = try fakeLaunchctl(in: fakeHome, startingSbdAfter: 7)
    let r = try sbd.run(
      ["service", "install"], env: ["SB_LAUNCH_AGENTS": "\(fakeHome)/Library/LaunchAgents", "SB_LAUNCHCTL": launchctl])
    #expect(r.status == 0, "\(r.stderr)")
    #expect(r.stdout.contains("waiting for sbd to load its sessions…"), "\(r.stdout)")
    #expect(r.stdout.contains("sbd runs as a launchd agent"), "\(r.stdout)")
  }

  @Test func serviceInstallFailsWhenSbdNeverAnswers() throws {
    let sbd = try Instance(startingSbd: false)
    let fakeHome = sbd.home.path
    let launchctl = try fakeLaunchctl(in: fakeHome)
    let r = try sbd.run(
      ["service", "install"],
      env: [
        "SB_LAUNCH_AGENTS": "\(fakeHome)/Library/LaunchAgents", "SB_LAUNCHCTL": launchctl, "SB_SERVICE_WAIT": "3",
      ])
    #expect(r.status == 1, "\(r.stdout)")
    #expect(r.stderr.contains("sbd did not answer. See \(sbd.home.log)"), "\(r.stderr)")
    #expect(r.stdout.contains("waiting for sbd to load its sessions…"), "\(r.stdout)")
  }

  @Test func pollJSONExitsNonZeroWhenThePollFails() throws {
    let github = try FakeGitHub()
    let sbd = try Instance(config: [
      "github": [
        "gh": .string("/nonexistent/gh"), "url": .string(github.url), "pollSeconds": .number(0),
      ]
    ])
    _ = try sbd.session(in: "PostHog/charts", branch: "haacked/cdp-dlq-runbook-lookup-step")
    let plain = try sbd.run(["poll"])
    #expect(plain.status == 1, "plain poll must fail for this setup: \(plain.stdout)")
    let json = try sbd.run(["poll", "--json"])
    #expect(json.stdout.contains("\"error\""))
    #expect(json.status == 1)
  }

  @Test func aSecondSbdRefusesAHomeThatAnotherProcessLocks() throws {
    let home = Home(path: try scratch())
    defer { try? FileManager.default.removeItem(atPath: home.path) }
    try home.create()
    let fd = open(home.lock, O_CREAT | O_RDWR, 0o600)
    try #require(fd >= 0)
    defer { close(fd) }
    try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
    let r = try runCommand(
      "\(Instance.bin)/sbd", ["--home", home.path], env: ProcessInfo.processInfo.environment, timeout: 5)
    #expect(r.status == 1, "\(r.stderr)")
    #expect(r.stderr.contains("another sbd"))
  }

  @Test func aSecondSbdLeavesTheRunningSbdServing() throws {
    let sbd = try Instance()
    let r = try runCommand(
      "\(Instance.bin)/sbd", ["--home", sbd.home.path], env: ProcessInfo.processInfo.environment, timeout: 5)
    #expect(r.status == 1, "\(r.stderr)")
    #expect(r.stderr.contains("another sbd"))
    #expect((try? sbd.client.call("ping", timeout: 2)) != nil)
  }
}
