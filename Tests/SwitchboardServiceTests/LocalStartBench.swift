import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

// The fixtures of the tests where a session on a host asks to start a session on this Mac.

/// This Mac's files with a hook on git and a tmux that runs nothing. It counts each git command. Every other program of
/// the bench is /usr/bin/true.
final class LocalStartMachine: ForwardingMachine, @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  private var hook: (words: [String], body: () throws -> Void)?
  private var paneHook: (() throws -> Void)?
  private var started: [PaneStart] = []
  private var failing: Pane?
  private var panes = ""
  private var shownScreen: String?
  private var typing: [Typing] = []

  /// One command that starts a program in a pane.
  struct PaneStart {
    var name: String
    var args: [String]
  }

  /// One tmux command of a paste.
  struct Typing {
    var args: [String]
    var input: Data?
  }

  var gitRuns: Int { lock.withLock { count } }

  /// Runs `body` before each git command that has all of `words` in its arguments, off the state queue.
  func onGit(_ words: String..., body: @escaping () throws -> Void) { lock.withLock { hook = (words, body) } }

  /// Runs `body` once, before the next read of this Mac's panes. The caller makes that read off the state queue.
  func onNextPaneRead(_ body: @escaping () throws -> Void) { lock.withLock { paneHook = body } }

  /// The panes that sbd asked tmux to start, those that `failStarts` failed included.
  var paneStarts: [PaneStart] { lock.withLock { started } }

  /// Makes tmux refuse to start each pane of this kind, or none.
  func failStarts(of pane: Pane?) { lock.withLock { failing = pane } }

  /// Makes tmux list one live pane, whose program is the process `pid`.
  func showPane(_ name: String, pid: Int) { lock.withLock { panes = "\(name)\t\(pid)\t0\t0\t999999\t\n" } }
  func showNoPane() { lock.withLock { panes = "" } }

  /// Makes tmux show this screen in each pane.
  func showScreen(_ text: String) { lock.withLock { shownScreen = text } }

  /// The commands that gave tmux a text, pasted it, or pressed keys.
  var typed: [Typing] { lock.withLock { typing } }

  private func tmux(_ args: [String], _ input: Data?) -> CommandResult? {
    lock.withLock {
      if args.contains("capture-pane"), let shownScreen {
        return CommandResult(status: 0, stdout: shownScreen, stderr: "")
      }
      if ["load-buffer", "paste-buffer", "send-keys"].contains(where: args.contains) {
        typing.append(Typing(args: args, input: input))
      }
      if args.contains("list-panes"), args.contains("-a") { return CommandResult(status: 0, stdout: panes, stderr: "") }
      guard args.contains("new-session"), let at = args.firstIndex(of: "-s"), at + 1 < args.count else { return nil }
      let name = args[at + 1]
      started.append(PaneStart(name: name, args: args))
      guard let failing, name.hasSuffix("-\(failing.rawValue)") else { return nil }
      return CommandResult(status: 1, stdout: "", stderr: "no space for a new pane")
    }
  }

  func run(
    _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
  ) throws -> CommandResult {
    if args.first == "-C" {
      let hook = lock.withLock {
        count += 1
        return self.hook
      }
      if let hook, hook.words.allSatisfy(args.contains) { try hook.body() }
    }
    if args.contains("list-panes") {
      let body = lock.withLock {
        defer { paneHook = nil }
        return paneHook
      }
      try body?()
    }
    if let answer = tmux(args, input) { return answer }
    return try LocalMachine().run(executable, args, env: env, input: input, timeout: timeout)
  }
}

func localStartCaller(_ id: String, _ host: String?) -> Session {
  var s = remoteSession(id, host: host)
  s.name = "name of \(id)"
  return s
}

/// A service and this Mac's checkout of acme/widgets. mini has `m1` to `m4`, other has `o1`, the per-session host boxes
/// has `b1`, and `l1` runs on this Mac.
struct LocalStartBench {
  let service: Service
  let home: Home
  let git: LocalStartMachine
  /// The folder of the checkout, the worktrees, and the account. Its last part is in each of their paths.
  let root: String
  let config: [String: JSON]
  /// The services of `relaunched`, whose links `withLocalStartBench` disconnects.
  var launched = Launched()

  final class Launched {
    var services: [Service] = []
  }

  var repo: String { "\(root)/widgets" }
  var trees: String { "\(root)/trees" }
  var account: String { "\(root)/account" }
  var mark: String { (root as NSString).lastPathComponent }

  /// A service on the same home, as after a restart of sbd, with the config's keys in `changes` replaced.
  func restarted(_ changes: [String: JSON] = [:]) throws -> LocalStartBench {
    var runtime = ServiceRuntime()
    runtime.machine = git
    let config = self.config.merging(changes) { $1 }
    let service = try makeService(home: home, config: config, runtime: runtime)
    for s in try service.store.sessions() { try service.reload(s.id) }
    return LocalStartBench(service: service, home: home, git: git, root: root, config: config)
  }

  /// A service on the same home that ran the whole `load` of a start of sbd, with the config's keys in `changes`
  /// replaced. It starts the recovery, which goes on after this returns.
  func relaunched(_ changes: [String: JSON] = [:]) throws -> LocalStartBench {
    var runtime = ServiceRuntime()
    runtime.machine = git
    let config = self.config.merging(changes) { $1 }
    let service = try makeService(home: home, config: config, runtime: runtime)
    service.appCode = self.service.appCode
    launched.services.append(service)
    try onLargeStack { try service.load() }
    service.queue.sync {}
    return LocalStartBench(service: service, home: home, git: git, root: root, config: config, launched: launched)
  }

  /// Replaces the checkout with a partial clone. Returns its upstream, which gives the clone each commit that git asks
  /// for.
  func usePartialClone() throws -> String {
    let upstream = "\(root)/upstream"
    try FileManager.default.removeItem(atPath: repo)
    try SwitchboardServiceTests.git(root, "init", "-q", "-b", "main", upstream)
    try SwitchboardServiceTests.git(upstream, "commit", "-q", "--allow-empty", "-m", "first")
    try SwitchboardServiceTests.git(upstream, "config", "uploadpack.allowFilter", "true")
    try SwitchboardServiceTests.git(upstream, "config", "uploadpack.allowAnySHA1InWant", "true")
    try SwitchboardServiceTests.git(root, "clone", "-q", "--filter=blob:none", "file://\(upstream)", repo)
    try SwitchboardServiceTests.git(
      repo, "remote", "set-url", "--push", "origin", "https://github.com/acme/widgets.git")
    return upstream
  }

  /// Sends `op` from the `cli` run that sbd placed in the session.
  func send(
    _ op: String, _ args: [String: JSON], from session: String, on site: SiteKey = .host("mini"), pid: Int? = nil
  )
    throws -> Response
  {
    let pid = pid ?? Int(getpid())
    let caller = Caller.client(pid: pid, auditToken: try ownAuditToken())
    return try HostScopeOpTests.whileRunning(HostScopeOpTests.placed(on: site, in: session), pid: pid, in: service) {
      service.handleOnLargeStack(Request(op: op, args: .object(args)), origin: .remote(site), caller: caller)
    }
  }

  func ask(
    _ branch: String = "robin/new", _ more: [String: JSON] = [:], from session: String = "m1",
    on site: SiteKey = .host("mini"),
    pid: Int? = nil
  ) throws -> Response {
    try send("local-start-ask", localStartAskArgs(branch, more), from: session, on: site, pid: pid)
  }

  /// The card id of an ask that must succeed.
  func opened(
    _ branch: String = "robin/new", _ more: [String: JSON] = [:], from session: String = "m1",
    on site: SiteKey = .host("mini"),
    sourceLocation: SourceLocation = #_sourceLocation
  ) throws -> Int {
    let answer = try ask(branch, more, from: session, on: site)
    return try #require(
      answer.result?["pending"]?.int, "the ask opened no card: \(answer.error ?? "\(answer)")",
      sourceLocation: sourceLocation)
  }

  func status(_ card: JSON, from session: String = "m1", on site: SiteKey = .host("mini")) throws -> Response {
    try send("local-start-pending", ["card": card], from: session, on: site)
  }

  func events(_ kind: String? = nil) throws -> [Event] {
    try service.queue.sync { try service.store.events() }.filter { kind == nil || $0.kind == kind }
  }

  /// The open cards of the new kind on the session, as this Mac's clients read them.
  func cards(_ session: String = "m1") throws -> [JSON] {
    try service.queue.sync { try (service.entries[session]?.facts.cards ?? []).map { try JSON(encoding: $0) } }
      .filter { $0["kind"] == "localStart" }
  }

  /// Records what an approval, a deny, or an expiry records.
  func decide(_ card: Int, _ decision: String, on session: String = "m1", _ more: [String: JSON] = [:]) {
    let data = more.merging(["card": .number(Double(card)), "decision": .string(decision)]) { $1 }
    service.queue.sync { _ = service.record(session, "local_start_decided", .object(data)) }
  }

  /// Everything that a start would change: the refs, the worktrees, the worktree folders, and the sessions.
  func untouched() throws -> [String] {
    [
      try SwitchboardServiceTests.git(repo, "for-each-ref"),
      try SwitchboardServiceTests.git(repo, "worktree", "list", "--porcelain"),
      (FileManager.default.subpaths(atPath: trees) ?? []).sorted().joined(separator: " "),
      service.queue.sync { service.entries.keys.sorted() }.joined(separator: " "),
    ]
  }
}

func localStartAskArgs(_ branch: String = "robin/new", _ more: [String: JSON] = [:]) -> [String: JSON] {
  ["repository": "acme/widgets", "branch": .string(branch), "prompt": "Fix the login page."].merging(more) { $1 }
}

/// The checkout that each bench copies, built once per test process because its git commands take about 0.5 s.
private let localStartTemplate: Result<String, any Error> = Result {
  let root = try makeShortTempFolder()
  atexit { if let path = try? localStartTemplate.get() { try? FileManager.default.removeItem(atPath: path) } }
  try buildLocalStartCheckout("\(root)/widgets")
  return root
}

/// Makes this Mac's checkout. Its own HEAD has a commit that origin lacks, and origin/release has one that main lacks.
/// origin holds the branch `on-the-remote`, which the checkout never fetched.
func makeLocalStartCheckout(_ path: String) throws {
  try FileManager.default.copyItem(atPath: "\(localStartTemplate.get())/widgets", toPath: path)
  // The fetch URL is the only absolute path that git reads from the copy.
  try git(path, "remote", "set-url", "origin", "\(path)/.git/origin.git")
}

private func buildLocalStartCheckout(_ path: String) throws {
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
  let script = """
    git init -q -b main . && git commit -q --allow-empty -m first && \(addOfflineOrigin("acme/widgets")) &&
    git push -q "$PWD/.git/origin.git" main && git checkout -q -b release && git commit -q --allow-empty -m release &&
    git push -q "$PWD/.git/origin.git" release && git fetch -q origin && git remote set-head origin main &&
    git -C .git/origin.git update-ref refs/heads/on-the-remote refs/heads/main &&
    git checkout -q main && git branch -q -D release && git commit -q --allow-empty -m unpushed && git tag v1 HEAD
    """
  let p = gitShell(script, in: path)
  p.standardOutput = FileHandle.nullDevice
  try p.run()
  p.waitUntilExit()
  try #require(p.terminationStatus == 0, "the checkout's git exited with \(p.terminationStatus)")
}

func withLocalStartBench(_ extra: [String: JSON] = [:], _ body: (LocalStartBench) throws -> Void) throws {
  let root = try makeShortTempFolder()
  defer { try? FileManager.default.removeItem(atPath: root) }
  try makeLocalStartCheckout("\(root)/widgets")
  try makeClaudeAccount("\(root)/account")
  let hosts: [String: JSON] = [
    "mini": ["kind": "ssh", "destination": .string(LinkBench.destination)],
    "other": ["kind": "ssh", "destination": "haacked@other.local"],
    "boxes": ["kind": "hogli", "layout": "perSession"],
  ]
  // A start that a missing guard lets through runs no claude or tmux.
  let own: [String: JSON] = [
    "claude": "/usr/bin/true", "tmux": "/usr/bin/true", "sessionNames": ["enabled": false],
    "ssh": .string(LinkBench.stub), "hosts": .object(hosts), "repos": ["acme/widgets": .string("\(root)/widgets")],
    "repoRoots": [], "worktreeRoot": .string("\(root)/trees"), "claudeConfigDirs": [.string("\(root)/account")],
    "env": ["CLAUDE_CONFIG_DIR": .string("\(root)/account")], "claudeArgs": ["--zq-claude-arg"], "model": "zq-model",
    "autoMode": true,
  ]
  let config = offlineConfig.merging(own) { $1 }.merging(extra) { $1 }
  let git = LocalStartMachine()
  var runtime = ServiceRuntime()
  runtime.machine = git
  try withHostService(hosts: hosts, config: config, runtime: runtime) { service, home in
    var sessions =
      ["m1", "m2", "m3", "m4"].map { localStartCaller($0, "mini") } + [
        localStartCaller("o1", "other"), localStartCaller("l1", nil),
      ]
    var b1 = localStartCaller("b1", "boxes")
    b1.box = Box(BoxRecord(workspace: "devbox-tester-b1"))
    sessions.append(b1)
    for s in sessions {
      try service.store.save(s)
      service.queue.sync { service.entries[s.id] = Service.Entry(session: s) }
    }
    let bench = LocalStartBench(service: service, home: home, git: git, root: root, config: config)
    defer {
      for service in bench.launched.services {
        for link in service.sites.all.values.map(\.link) { link.disconnect() }
      }
    }
    try body(bench)
  }
}

/// Each file below the folder, by its path.
func fileContents(_ folder: String) throws -> [String: Data] {
  var files: [String: Data] = [:]
  for path in try FileManager.default.subpathsOfDirectory(atPath: folder) where !isDirectory("\(folder)/\(path)") {
    files[path] = try Data(contentsOf: URL(fileURLWithPath: "\(folder)/\(path)"))
  }
  return files
}
