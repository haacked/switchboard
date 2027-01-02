import Dispatch
import Foundation

@testable import SwitchboardCore
@testable import SwitchboardService

/// One run of claude's hook command.
struct SimHook {
  let session: String
  let payload: JSON
  /// Its place in the session's `SimHistory.hooks`.
  let number: Int
  /// The id that the shim on the host made, or nil for a hook on this Mac.
  var id: String?
  /// The connection whose forward took the hook, or nil when the host had none.
  var shell: SimShell?

  var name: String { payload["hook_event_name"]?.string ?? "" }
}

/// How sbd misses the answer of a command to the host.
enum MissedAnswer: Equatable, Sendable {
  /// The host's own time limit ends the command.
  case timeout
  /// The host sends nothing for this long. A short silence only makes the answer late.
  case silence(milliseconds: Int)
  /// The connection closes.
  case drop
}

/// The network to the host. It stays the same when sbd restarts.
final class SimLink {
  private let sim: Simulation
  /// Until when every connection fails, in the simulation's microseconds.
  private var downUntil: Int64 = 0
  /// When the host's silence ends, in the simulation's microseconds.
  fileprivate(set) var silentUntil: Int64 = 0
  fileprivate(set) var shell: SimShell?
  /// When sbd last sent a command of the host's setup.
  fileprivate(set) var setupTried: Int64 = 0
  /// How many answers sbd missed.
  fileprivate(set) var missed = 0

  init(_ sim: Simulation) { self.sim = sim }

  var isDown: Bool { downUntil > sim.microseconds }

  var isSilent: Bool { silentUntil > sim.microseconds }

  /// Whether sbd has a connection that finished its handshake.
  var isUp: Bool { shell?.ready != nil }

  /// Whether sbd got the spool and then the panes over that connection, which are the first and the last answer of a
  /// reconcile.
  var isRead: Bool { isUp && shell?.gavePanes == true }

  func end(of sbd: SimSbd) {
    guard let shell, shell.isOf(sbd) else { return }
    shell.kill()
    self.shell = nil
  }

  func drop(milliseconds: Int = 3_600_000) {
    downUntil = max(downUntil, sim.microseconds + Int64(milliseconds) * 1000)
    shell?.end("Connection to sim closed by remote host.")
  }

  func restore() {
    downUntil = 0
    silentUntil = min(silentUntil, sim.microseconds)
  }
}

/// The host's shell at the end of one connection. Like `RemoteShell`, it runs one command at a time.
final class SimShell: HostShell, @unchecked Sendable {
  /// A command that waits for its answer.
  private final class Flight {
    /// When the answer reaches sbd. Its caller goes on then, or later when another job runs meanwhile.
    var ends: Int64
    /// Whether the connection closes then.
    var breaks = false
    /// Runs a command that the silence held back. The host runs it before any command that sbd sent later.
    var late: (() -> Void)?
    /// Whether the shell was open when the flight ended, or nil while it has not ended.
    var answered: Bool?

    init(ends: Int64) { self.ends = ends }
  }

  let pid: Int32 = 0
  private(set) var isRunning = true
  private(set) var ready: RemoteShellProtocol.Ready?
  var isOpen: Bool { isRunning }
  /// Whether the host's hooks reach sbd through it.
  fileprivate(set) var forwards = false
  private var gaveSpool = false
  private(set) var gavePanes = false
  private unowned let sbd: SimSbd
  private let onReady: @Sendable (RemoteShellProtocol.Ready) -> Void
  private let onClose: @Sendable (String) -> Void
  private var flights: [Flight] = []
  private var world: LifecycleWorld { sbd.world }
  private var sim: Simulation { world.sim }

  init(
    _ sbd: SimSbd, onReady: @escaping @Sendable (RemoteShellProtocol.Ready) -> Void,
    onClose: @escaping @Sendable (String) -> Void
  ) {
    self.sbd = sbd
    self.onReady = onReady
    self.onClose = onClose
  }

  func close() { end("closed") }

  func end(_ reason: String) {
    guard isRunning else { return }
    kill()
    onClose(reason)
  }

  /// Ends it as the end of its sbd does, which nobody hears of.
  func kill() {
    // The clock alone can have passed the end of a flight, and its answer came before this end.
    for flight in flights { land(flight) }
    isRunning = false
    ready = nil
    forwards = false
  }

  func isOf(_ sbd: SimSbd) -> Bool { self.sbd === sbd }

  fileprivate func connect(after microseconds: Int64) {
    sim.send(on: .global(), after: Double(microseconds) / 1_000_000, owner: sbd) { [self] in
      guard isRunning else { return }
      if world.link.isDown { return end("ssh: connect to host sim port 22: Connection refused") }
      if world.link.isSilent { return connect(after: world.link.silentUntil - sim.microseconds) }
      let answer = RemoteShellProtocol.Ready(stat: .gnu)
      ready = answer
      onReady(answer)
    }
  }

  /// The simulation's clock is not the wall clock, so `sendBy` limits nothing here.
  func run(
    _ argv: [String], env: [String: String]?, input: Data?, timeout: Double?, deadline: Double?, sendBy: Date?
  ) throws -> RemoteResult {
    guard sim.checkThread("the host command \(argv.prefix(6))"), !sbd.dead else { throw SimSbd.Died() }
    try requireOpen()
    try awaitTurn(deadline.map(Self.microseconds))
    // It throws for each command that the real shell refuses before it sends.
    _ = try RemoteShellProtocol.request(seq: 1, argv: argv, env: env, input: nil, timeout: timeout)
    sim.takeOneMillisecond()
    let isTmux = argv[0] == world.host.tmuxPath
    world.noteSent(argv[0], Array(argv.dropFirst()), to: world.host)
    let name = LifecycleWorld.name(argv)
    // `RemoteSite.prepare` holds the lock of the site's setup while it sends these.
    let inSetup = ["setup", "hook setup"].contains(name)
    if let failed = try world.faults.beforeCommand(name, isTmux: isTmux, for: world.session(in: argv), of: sbd) {
      return Self.result(failed)
    }
    if inSetup { world.link.setupTried = sim.now }
    let loss = world.faults.nextMissedAnswer(name, for: world.session(in: argv))
    let onStateQueue = SimSbd.isOnStateQueue
    let runs = { [world, sbd] in
      world.sent(by: sbd, onStateQueue: onStateQueue) { world.runOnHost(argv, input: input) }
    }
    var answer = loss?.ran == false ? nil : runs()
    var showAnswer = world.takeSightings()
    world.faults.afterCommand(name, of: sbd)

    let patience = deadline.map(Self.microseconds) ?? .max
    let flight = Flight(ends: sim.microseconds)
    switch loss?.answer {
    case nil: break
    case .timeout: flight.ends += Self.microseconds(timeout ?? RemoteSite.fallbackSeconds)
    case .drop: flight.breaks = true
    case .silence(let milliseconds):
      let silence = Int64(milliseconds) * 1000
      world.link.silentUntil = sim.microseconds + silence
      flight.breaks = silence >= patience
      flight.ends += min(silence, patience)
    }
    if answer == nil, !flight.breaks, loss?.answer != .timeout {
      // The world notes which job read a prompt box and which one pasted. Another job's command can run this one.
      let sender = sim.running
      flight.late = { [world, sim] in
        sim.run(as: sender) {
          answer = runs()
          showAnswer = world.takeSightings()
        }
      }
    }
    flights.append(flight)
    // Another job can move the clock past the flight's end before this caller goes on.
    sim.send(on: .global(), at: flight.ends, owner: sbd) { [self] in land(flight) }
    sbd.pass(flight.ends - sim.microseconds, inSetup: inSetup)
    flights.removeLast()

    if sbd.dead { throw SimSbd.Died() }
    land(flight)
    // sbd refuses what it asked the host once the connection is gone, also when this answer came before. Only an
    // answer that sbd used shows it anything, and counts as a read of the host.
    let used = flight.answered == true && isRunning && !flight.breaks && loss?.answer != .timeout
    if !used { world.link.missed += 1 }
    guard flight.answered == true else { throw Self.closed }
    if flight.breaks {
      let reason = "the host did not answer the command (\(argv[0])), so it may or may not have run"
      end(reason)
      throw APIError(reason)
    }
    if loss?.answer == .timeout { return RemoteResult(status: 143, stdout: Data(), stderr: Data()) }
    showAnswer { _ in used }
    if used, name == "spool read" { gaveSpool = true }
    if used, name == "pane read", gaveSpool { gavePanes = true }
    return Self.result(answer!)
  }

  /// Waits for the command in flight. This thread is the only one, so that command's caller goes on later, and a
  /// connection that will close under it is closed for this command too.
  private func awaitTurn(_ limit: Int64?) throws {
    guard let flight = flights.last else { return }
    let wait = flight.ends - sim.microseconds
    if let limit, wait > limit {
      sbd.pass(limit)
      throw RemoteShell.notSent
    }
    sbd.pass(max(0, wait))
    if sbd.dead { throw SimSbd.Died() }
    land(flight)
    try requireOpen()
    if flight.breaks { throw Self.unsent }
  }

  /// Ends the flight once, at the first moment that anything finds the clock at its end. `RemoteShell` gives the caller
  /// the answer then, so what closes the shell later does not take it back. The host runs a command that the silence
  /// held back unless the connection closed first.
  private func land(_ flight: Flight) {
    guard flight.answered == nil, sim.microseconds >= flight.ends else { return }
    flight.answered = ready != nil
    if ready != nil { flight.late?() }
  }

  private static let closed = APIError("the host's shell closed before the answer arrived")
  private static let unsent = HostCommandNotSent(description: "the host's shell is closed")

  private func requireOpen() throws { if ready == nil { throw Self.unsent } }

  private static func microseconds(_ seconds: Double) -> Int64 { Int64(seconds * 1_000_000) }

  private static func result(_ r: CommandResult) -> RemoteResult {
    RemoteResult(status: r.status, stdout: Data(r.stdout.utf8), stderr: Data(r.stderr.utf8))
  }
}

extension SimSbd: SSHRunner {
  func open(
    _ ssh: String, _ args: [String], env: [String: String]?,
    onReady: @escaping @Sendable (RemoteShellProtocol.Ready) -> Void, onClose: @escaping @Sendable (String) -> Void
  ) throws -> any HostShell {
    guard world.sim.checkThread("the start of ssh"), !dead else { throw Died() }
    // The host allows one session per connection, as `MaxSessions 1` does in sshd. So `HostLink.withChannel` gets no
    // other shell, and runs its command in the connection's shell.
    guard args.contains("-M") else { throw APIError("the simulated host allows no second session") }
    let shell = SimShell(self, onReady: onReady, onClose: onClose)
    world.link.shell = shell
    shell.connect(after: 300_000)
    return shell
  }

  func run(_ ssh: String, _ args: [String], env: [String: String]?, timeout: Double) throws -> CommandResult {
    guard world.sim.checkThread("ssh \(args)"), !dead else { throw Died() }
    world.sim.takeOneMillisecond()
    if args.contains("-G") { return world.answer("controlpath \(world.home.sshFolder)/sim\n") }
    guard let i = args.firstIndex(of: "-O") else { return world.unknown(ssh, args) }
    guard let shell = world.link.shell, shell.ready != nil else { return world.refuse("Control socket connect failed") }
    switch args[i + 1] {
    case "check": return world.answer("Master running (pid=\(shell.pid))\n")
    case "forward": shell.forwards = true
    case "cancel": shell.forwards = false
    default: return world.unknown(ssh, args)
    }
    return world.answer()
  }
}

/// The host's side of the scripts that sbd sends. Each is matched by its constant, and none runs in a shell.
extension LifecycleWorld {
  static let hostName = "mini"
  static let hostKey = SiteKey.host(hostName)
  var sshPath: String { "\(home.path)/sim-ssh" }
  private var python: String { "\(host.sbFolder)/sim-python" }
  private var hostHome: String { (host.sbFolder as NSString).deletingLastPathComponent }
  private var spoolPath: String { "\(host.sbFolder)/spool.jsonl" }
  private var hostClockMs: Int64 { sim.now - host.clockOffsetMs }

  /// The names that a fault can be drawn for.
  static let tmuxCommands = [
    "set-environment", "show-environment", "show-options", "set-option", "list-panes", "new-session", "kill-session",
    "load-buffer", "paste-buffer", "send-keys", "capture-pane", "display-message",
  ]
  static let hostCommands = [
    "setup", "hook setup", "pane read", "kill", "alive", "screen read", "launcher", "spool read", "spool cut",
    "file or agents",
  ]

  /// The tmux command, the script, or the program that sbd sends.
  static func name(_ argv: [String]) -> String {
    let scripts = [
      RemoteSite.setupScript: "setup", RemoteSite.hookScript: "hook setup", RemoteSite.readScript: "pane read",
      RemoteSite.killScript: "kill", RemoteSite.aliveScript: "alive", TerminalHost.answeredScript: "screen read",
      Service.launcherScript: "launcher", Service.spoolReadScript: "spool read",
    ]
    if argv.count > 5, argv[1] == "-S" { return argv[5] }
    if argv.contains("spool-drop") { return "spool cut" }
    return argv.count > 2 ? scripts[argv[2]] ?? "file or agents" : argv[0]
  }

  func runOnHost(_ argv: [String], input: Data?) -> CommandResult {
    if argv.starts(with: ["/bin/sh", "-c"]), argv.count > 2 {
      return runScript(argv[2], Array(argv.dropFirst(4)), input: input) ?? unknown("/bin/sh", Array(argv.dropFirst()))
    }
    if argv.starts(with: [python, "\(host.sbFolder)/bin/sb-shim", "spool-drop"]) {
      return cutSpool(Array(argv.dropFirst(3)), input: input)
    }
    if argv.starts(with: ["/bin/sh"] + Service.claudeShellFlags) { return listAgents(argv.last!) }
    return run(argv[0], Array(argv.dropFirst()), input: input, on: host)
  }

  private func runScript(_ script: String, _ args: [String], input: Data?) -> CommandResult? {
    let files = LocalMachine()
    let no = refuse("", status: RemoteShellProtocol.noStatus)
    func text(_ of: [String]) -> String { of[2] }
    switch script {
    case RemoteSite.setupScript: return setUp()
    case RemoteSite.hookScript: return answer()
    case RemoteSite.readScript:
      let panes = run(args[0], ["-S", args[1], "-f", args[2], "list-panes", "-a", "-F", args[3]], input: nil, on: host)
      return answer("\(panes.status)\0\(panes.stdout)\(panes.stderr)\00\0\(host.processRows)\0")
    case RemoteSite.aliveScript:
      return answer(host.processRows.split(separator: "\n").map { "\($0.prefix { $0 != " " })\n" }.joined() + "done\n")
    case RemoteSite.killScript:
      guard let pid = Int(args[0]), host.processTable().row(pid)?.ppid == Int(args[1]) else {
        return refuse("", status: 3)
      }
      signal(pid, SIGTERM, on: host)
      return answer()
    case TerminalHost.answeredScript:
      let screen = run(args[0], Array(args.dropFirst()), input: nil, on: host)
      return answer("\(screen.status)\0\(screen.stdout)\(screen.stderr)x\0")
    case Service.launcherScript:
      return write {
        try files.createFolder(args[0])
        try input?.write(to: URL(fileURLWithPath: "\(args[0])/claude.sh"))
      }
    case Service.spoolReadScript:
      guard let spool = files.read(args[0], from: 0, count: nil) else { return refuse("", status: 3) }
      return answer(spool.base64EncodedString() + "\n")
    case text(RemoteShellProtocol.read("", from: 0, count: nil)):
      let count = args[2] == "all" ? nil : Int(args[2])
      return files.read(args[0], from: UInt64(args[1])! - 1, count: count)
        .map { answer(String(decoding: $0, as: UTF8.self)) } ?? no
    case text(RemoteShellProtocol.size("", .gnu)):
      return files.size(args[0]).map { answer("\($0) \(modified(args[0]).timeIntervalSince1970)\n") } ?? no
    case text(RemoteShellProtocol.modified("", .gnu)):
      return files.exists(args[0]) ? answer("0 \(modified(args[0]).timeIntervalSince1970)\n") : no
    case text(RemoteShellProtocol.exists("")): return files.exists(args[0]) ? answer() : no
    case text(RemoteShellProtocol.isFolder("")): return files.isFolder(args[0]) ? answer() : no
    case text(RemoteShellProtocol.list("")):
      return files.isFolder(args[0]) ? answer(files.list(args[0]).sorted().map { "\($0)\0" }.joined()) : no
    case text(RemoteShellProtocol.find("", inFoldersOf: "")):
      return files.find(args[1], inFoldersOf: args[0]).map { path in
        answer(((path as NSString).deletingLastPathComponent as NSString).lastPathComponent)
      } ?? no
    default: return nil
    }
  }

  private func write(_ body: () throws -> Void) -> CommandResult {
    do { try body() } catch { sim.fail("the host can't write a file: \(error)") }
    return answer()
  }

  private func setUp() -> CommandResult {
    _ = write { try FileManager.default.createDirectory(atPath: host.sbFolder, withIntermediateDirectories: true) }
    let fields = [
      hostHome, host.tmuxPath, "\(hostHome)/sim-git", python, "/bin/sh", "sim", "en_US.UTF-8",
      String(hostClockMs * 1_000_000),
    ]
    return answer(fields.map { "\($0)\0" }.joined())
  }

  /// `command` is that of `OutputToken`.
  private func listAgents(_ command: String) -> CommandResult {
    guard let match = command.wholeMatch(of: #/printf '%s\\n' (\S+); exec (.+) agents --json/#),
      match.output.2.contains(host.claudePath)
    else { return unknown("/bin/sh", [command]) }
    return answer("\(match.output.1)\n" + run(host.claudePath, ["agents", "--json"], input: nil, on: host).stdout)
  }

  // MARK: Hooks

  /// The shim writes each hook to the spool, and then sends it when the forward is up.
  func spool(_ payload: JSON, of claude: SimClaude, number place: Int) -> SimHook {
    let clock = String(hostClockMs * 1_000_000 + Int64(number()))
    let id = String(repeating: "0", count: 20 - clock.count) + clock + "-\(claude.pid)-a1b2"
    let line: JSON = ["v": 1, "id": .string(id), "session": .string(claude.session), "payload": payload]
    let old = FileManager.default.contents(atPath: spoolPath) ?? Data()
    _ = write { try (old + Data("\(line.text)\n".utf8)).write(to: URL(fileURLWithPath: spoolPath)) }
    let shell = link.shell.flatMap { $0.forwards ? $0 : nil }
    return SimHook(session: claude.session, payload: payload, number: place, id: id, shell: shell)
  }

  private func cutSpool(_ args: [String], input: Data?) -> CommandResult {
    guard args.count == 4, let count = Int(args[0]), args[2] == "0", let ranges = Int(args[3]),
      let bounds = try? JSONCoding.decoder.decode([Int].self, from: input ?? Data()), bounds.count == 2 * ranges
    else { return unknown("sb-shim", args) }
    let keep = Set((0..<ranges).flatMap { bounds[2 * $0]..<bounds[2 * $0 + 1] })
    let spool = FileManager.default.contents(atPath: spoolPath) ?? Data()
    guard spool.count >= count, sha256Hex(spool.prefix(count)) == args[1] else { return refuse("the spool changed") }
    let lines = spool.prefix(count).split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).dropLast()
    let kept = lines.enumerated().filter { keep.contains($0.offset) }.flatMap { $0.element + "\n".utf8 }
    _ = write { try (Data(kept) + spool.dropFirst(count)).write(to: URL(fileURLWithPath: spoolPath)) }
    return answer("[]")
  }
}
