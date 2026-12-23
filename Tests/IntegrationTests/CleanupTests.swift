import Foundation
import SwitchboardCore
import TestHomes
import Testing

/// The pids of the processes whose arguments match the pattern.
func processes(matching pattern: String) -> [String] {
  ((try? runCommand("/usr/bin/pgrep", ["-f", pattern]))?.stdout ?? "").split(separator: "\n").map(String.init)
}

/// The processes whose arguments name a path in the home, as Fixtures/reap
/// finds them.
func processes(of home: String) -> [String] {
  processes(matching: "\(home)(/| |$)")
}

extension Instance {
  /// Starts a session whose stub waits in a permission dialog, with a
  /// background hook, a terminal reader, and a polling loop.
  func newInADialog() throws -> SessionSummary {
    let s = try new(prompt: "perm touch x")
    try waitFor(s.id, "the card") { !$0.cards.isEmpty }
    return s
  }

}

func reaped(_ home: String) -> Bool {
  processes(of: home).isEmpty && !FileManager.default.fileExists(atPath: home)
}

@Suite(.blocking(timeLimit: .seconds(120))) struct CleanupTests {
  @Test func theStubEndsWhenItsTerminalCloses() throws {
    let sbd = try Instance()
    let s = try sbd.newInADialog()
    let t = try sbd.client.terminals(s.id)
    #expect(try runCommand(t.tmux, ["-S", t.socket, "kill-server"]).status == 0)
    try sbd.waitFor("the stub to exit") { processes(matching: sbd.home.claudeSettings(s.id)).isEmpty }
    try sbd.waitFor("the held hook to end") { !sbd.heldHookRuns() }
  }

  @Test func deinitEndsEveryProcessOfTheHome() throws {
    var sbd: Instance? = try Instance()
    _ = try sbd!.newInADialog()
    let home = sbd!.home.path
    #expect(!processes(of: home).isEmpty)
    #expect(!processes(matching: "/sbd --home \(home)$").isEmpty)
    sbd = nil
    #expect(reaped(home))
  }

  @Test func aNewHomeStartsTheWatcherOfThisTestProcess() throws {
    let home = try TestHome.make()
    defer { _ = try? TestHome.reap(home) }
    #expect(!processes(matching: "/reap --watch \(getpid())$").isEmpty)
  }

  @Test func reapsTheHomesOfATestProcessAfterItExits() throws {
    let sbd = try Instance()
    _ = try sbd.newInADialog()
    let owner = try startSleep("/bin/sleep")
    defer { owner.terminate() }
    try TestHome.setOwner(owner.processIdentifier, of: sbd.home.path)
    let watcher = try TestHome.watch(owner.processIdentifier)
    // The reap below then comes from the watcher's sweep after the owner exits.
    try sbd.waitFor("the watcher's first sweep") { try finishedFirstSweep(watcher) }
    #expect(!processes(of: sbd.home.path).isEmpty)
    #expect(FileManager.default.fileExists(atPath: sbd.home.path))
    // A signal to the whole run, such as a Ctrl-C, reaches the watcher too.
    for signal in [SIGINT, SIGHUP, SIGTERM] { kill(watcher, signal) }
    kill(owner.processIdentifier, SIGKILL)
    try sbd.waitFor("the reap") { reaped(sbd.home.path) }
  }

  @Test func reapsTheHomesOfEarlierRunsWhoseTestProcessExited() throws {
    let sbd = try Instance()
    _ = try sbd.newInADialog()
    let live = try Instance()
    let unowned = try Instance()
    try FileManager.default.removeItem(atPath: "\(unowned.home.path)/owner.pid")
    let owner = try runProcess("/usr/bin/true")
    try TestHome.setOwner(owner, of: sbd.home.path)
    #expect(try TestHome.reapOrphans().status == 0)
    #expect(reaped(sbd.home.path))
    for spared in [live, unowned] {
      #expect(!processes(of: spared.home.path).isEmpty)
      #expect(FileManager.default.fileExists(atPath: spared.home.path))
    }
  }

  @Test(arguments: ["/tmp/sb-app.XXXXXX", "/tmp/sb-sbapp.XXXXXX"])
  func reapsTheAppFolderOfATestProcessAfterItExits(_ template: String) throws {
    let owner = try startSleep("/bin/sleep")
    defer { owner.terminate() }
    let folder = try AppFolder(template, owner: owner.processIdentifier)
    let watcher = try TestHome.watch(owner.processIdentifier)
    #expect(poll { (try? finishedFirstSweep(watcher)) == true })
    #expect(folder.exists)
    kill(owner.processIdentifier, SIGKILL)
    #expect(poll { !folder.exists })
  }

  @Test func reapsAnAppFolderAndTheProgramsThatStillRunFromIt() throws {
    let folder = try AppFolder("/tmp/sb-sbapp.XXXXXX", owner: getpid())
    let stray = try startSleep(folder.sleep)
    // Its arguments name the folder, as a claude's prompt can, but it does not run from the folder.
    let bystander = try startLoop(naming: folder.sleep)
    defer { for p in [stray, bystander] where p.isRunning { kill(p.processIdentifier, SIGKILL) } }
    // Another run's sweep can reap the folder from here on, so the checks poll.
    try TestHome.setOwner(try runProcess("/usr/bin/true"), of: folder.path)
    #expect(try TestHome.reapOrphans().status == 0)
    #expect(poll { !folder.exists })
    #expect(poll { !stray.isRunning })
    #expect(bystander.isRunning)
  }

  @Test func keepsAnAppFolderWhoseTestProcessRunsOrIsUnknown() throws {
    let live = try AppFolder("/tmp/sb-sbapp.XXXXXX", owner: getpid())
    let unowned = try AppFolder("/tmp/sb-app.XXXXXX", owner: nil)
    let user = try startSleep(live.sleep)
    defer { kill(user.processIdentifier, SIGKILL) }
    #expect(try TestHome.reapOrphans().status == 0)
    #expect(live.exists)
    #expect(unowned.exists)
    #expect(user.isRunning)
  }

  /// pgrep exits 0 when a program still runs from the folder, and 3 when pgrep itself fails.
  @Test(arguments: [0, 3]) func keepsAnAppFolderUnlessPgrepFindsNoProgram(_ status: Int) throws {
    let bin = try TestHome.make()
    defer { _ = try? TestHome.reap(bin) }
    // The sweep runs these stubs, so it ends no process and removes no folder.
    for (name, status) in [("pkill", 1), ("pgrep", status), ("rm", 0)] {
      let stub = "#!/bin/sh\nprintf '%s\\n' \"$*\" >>'\(bin)/\(name).log'\nexit \(status)\n"
      try stub.write(toFile: "\(bin)/\(name)", atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(bin)/\(name)")
    }
    func log(_ name: String) -> String { (try? String(contentsOfFile: "\(bin)/\(name).log", encoding: .utf8)) ?? "" }
    var path = ""
    // Another run's sweep can reap the folder before this sweep reaches it, so each try makes a new folder.
    let reached = poll {
      guard let owner = try? runProcess("/usr/bin/true"),
        let folder = try? AppFolder("/tmp/sb-sbapp.XXXXXX", owner: owner),
        (try? TestHome.reapOrphans(env: ["PATH": "\(bin):/usr/bin:/bin"])) != nil
      else { return false }
      path = folder.path
      return log("pgrep").contains(folder.path.suffix(6))
    }
    #expect(reached)
    #expect(!log("rm").contains(path))
  }

  @Test func keepsAFolderThatOnlyResemblesAnAppFolder() throws {
    // Seven characters follow the last dot.
    let folder = try AppFolder("/tmp/sb-sbapp.aXXXXXX", owner: try runProcess("/usr/bin/true"))
    #expect(try TestHome.reapOrphans().status == 0)
    #expect(folder.exists)
  }

  @Test func theTestProcessOwnsItsAppFolders() throws {
    for folder in [try SbAsApp.folder(), try AppBeside.folder()] {
      #expect(try String(contentsOfFile: "\(folder)/owner.pid", encoding: .utf8) == String(getpid()))
    }
  }

  @Test(arguments: ["/tmp/sbt.", "/var/sbt.abcdef", "/tmp/sbt.ab-def", "/tmp/sbt.ab/def", "/tmp/sbt.abcdefg"])
  func refusesAHomeThatMkdtempDidNotMake(_ path: String) throws {
    // The decoy's arguments name the path, so a reap of the path would end it.
    let decoy = try startLoop(naming: "\(path)/decoy")
    defer { decoy.terminate() }
    #expect(try TestHome.reap(path).status != 0)
    #expect(processes(of: path).contains(String(decoy.processIdentifier)))
  }
}

/// Runs the program to its end, and returns its pid.
private func runProcess(_ path: String) throws -> pid_t {
  let p = try start(path)
  p.waitUntilExit()
  return p.processIdentifier
}

/// Whether the condition holds within 20 s, or longer on CI.
private func poll(_ done: () -> Bool) -> Bool {
  let deadline = Date().addingTimeInterval(20 * Instance.timeoutScale)
  while !done() {
    guard Date() < deadline else { return false }
    usleep(50_000)
  }
  return true
}

/// Whether the watcher finished its first sweep. It runs `sleep 1` only while it polls its owner, after that sweep.
/// A sweep can run `sleep 0.1`.
private func finishedFirstSweep(_ watcher: pid_t) throws -> Bool {
  try runCommand("/usr/bin/pgrep", ["-P", String(watcher), "-f", "^sleep 1$"]).status == 0
}

/// The sleep outlasts `poll`, so a process that ends during a poll did not end by itself.
private func startSleep(_ path: String) throws -> Process { try start(path, ["600"]) }

/// Starts a process that names the path only in a later argument.
/// A loop keeps sh from exec'ing a lone command, which would drop the path.
private func startLoop(naming path: String) throws -> Process {
  try start("/bin/sh", ["-c", "while :; do sleep 0.1; done", path])
}

private func start(_ path: String, _ arguments: [String] = []) throws -> Process {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: path)
  p.arguments = arguments
  try p.run()
  return p
}

/// A folder named as a test process's folder for sbd is, with a link to `sleep` in place of sbd. deinit removes it.
private final class AppFolder {
  let path: String
  var sleep: String { "\(path)/sleep" }
  var exists: Bool { FileManager.default.fileExists(atPath: path) }

  init(_ template: String, owner: pid_t?) throws {
    path = try TestHome.makeFolder(template)
    try FileManager.default.createSymbolicLink(atPath: sleep, withDestinationPath: "/bin/sleep")
    if let owner {
      try TestHome.setOwner(owner, of: path)
    } else {
      try FileManager.default.removeItem(atPath: "\(path)/owner.pid")
    }
  }

  deinit { try? FileManager.default.removeItem(atPath: path) }
}
