import CryptoKit
import Foundation
import SwitchboardCore
import os

/// The one ssh connection to a remote host: an `ssh -M` master whose own session is the host's
/// `RemoteShell`. Nothing opens it until `connect()`. While it is wanted, it tries again after
/// each failure, on the schedule of `retryDelayMs`.
///
/// Before an attempt starts ssh, it removes a socket file that a dead master left at the
/// control path. It unlinks only a Unix socket file that no open socket is bound to, that is
/// a direct child of `$SB_HOME/ssh`, at the path that `ssh -G` printed for the destination, and
/// only while `$SB_HOME/ssh` is a folder and not a symlink. It opens that folder once, and
/// every one of these checks and the unlink go through that descriptor. In every other case
/// the attempt fails and deletes nothing.
///
/// `shell()` runs one command at a time. `withChannel` gives a command that can take long a shell of its own.
final class HostLink: @unchecked Sendable {
  struct Status {
    var state: LinkState
    /// The clock time when the link entered `state`.
    var since: Int64
    /// Failures in a row. A successful attempt keeps the count, so a host that drops each
    /// connection at once still backs off. `connect()` and `disconnect()` reset it.
    var failures: Int
    var retryAt: Int64?
    var error: String?
    /// Why the link last failed. A retry clears `error` while it runs and keeps this, so the cause of a drop
    /// stays known between attempts. It is nil while the link is `connected` or `disconnected`.
    var lastFailure: String?
    /// How many times the link has become `connected`. It names one connection.
    var connection = 0
  }

  /// An attempt fails when this long passes before the handshake and the control socket check.
  static let attemptLimitMs: Int64 = 60_000
  /// A connection that stayed up this long starts a new run of failures when it closes.
  static let stableMs: Int64 = 60_000
  /// How long an attempt waits for the last ssh process to exit.
  private static let exitSeconds = 5.0
  private static let options = [
    "ControlPersist=no", "ServerAliveInterval=10", "ServerAliveCountMax=6", "ForwardAgent=yes", "BatchMode=yes",
  ]

  let config: HostConfig
  let destination: String
  private let ssh: String
  private let home: Home
  /// The environment of every ssh that the link runs, or nil for sbd's own.
  private let environment: [String: String]?
  /// How long `withChannel` waits for its shell's handshake.
  private let channelSeconds: Double
  private let now: @Sendable () -> Int64

  /// Guards `current`, `generation`, `open`, and `channels`.
  private let lock = NSLock()
  private var current: Status
  /// Names the attempt or connection that may change the link's state. Every change of state
  /// but the one to `connected` raises it, so a result from an older attempt is dropped.
  private var generation = 0
  /// The shell of the current attempt or connection.
  private var open: RemoteShell?
  /// The shells of the `withChannel` calls on the current connection.
  private var channels: [RemoteShell] = []

  /// Runs the attempts one at a time, so the state lock never waits for ssh.
  private let queue: DispatchQueue
  /// The shell that the last attempt started, and its control path. Only `queue` reads and
  /// writes them.
  private var started: RemoteShell?
  private var controlPath: String?
  /// The control path of the current connection. The lock guards it.
  private var connectedControlPath: String?
  /// A new id for each connection. `Status.connection` starts again at 0 in each run of sbd, so it can't name a
  /// connection to the app. The lock guards it.
  private var connectionId = ""

  init(
    config: HostConfig, destination: String, ssh: String, home: Home, environment: [String: String]? = nil,
    channelSeconds: Double = HostTimeouts.sshHelperSeconds, now: @escaping @Sendable () -> Int64
  ) {
    self.config = config
    self.destination = destination
    self.ssh = ssh
    self.home = home
    self.environment = environment
    self.channelSeconds = channelSeconds
    self.now = now
    current = Status(state: .disconnected, since: now(), failures: 0)
    queue = DispatchQueue(label: "HostLink.\(config.name)")
  }

  var status: Status { lock.withLock { current } }

  /// The host's machine. Its commands fail at once while the link is not `connected`.
  var machine: SSHMachine { machine(slack: SSHMachine.defaultDeadlineSlack, check: nil) }

  /// The host's machine with a local deadline `slack` seconds after each command's timeout. It reports each
  /// command that got no answer to `check`.
  func machine(slack: Double, check: AnswerCheck?) -> SSHMachine {
    SSHMachine(
      shell: { [self] in try shell() }, channel: { [self] in try withChannel($0) }, deadlineSlack: slack, check: check)
  }

  /// The ControlPath of the current connection's ssh master, or nil while the link is not `connected`.
  var resolvedControlPath: String? { lock.withLock { current.state == .connected ? connectedControlPath : nil } }

  /// The route of a terminal through the current connection's master, or nil while the link is not `connected`. An
  /// attempt connects only with an absolute ssh path.
  var route: SSHRoute? { lock.withLock { currentRoute } }

  /// The caller holds the lock.
  private var currentRoute: SSHRoute? {
    guard current.state == .connected, let path = connectedControlPath else { return nil }
    return SSHRoute(ssh: ssh, destination: destination, controlPath: path, connection: connectionId)
  }

  /// Asks the current connection's ssh master to forward the socket at `remote` on the host to the socket at
  /// `local` on this Mac. The forward lasts as long as the connection. It throws ssh's text when the master
  /// or the host refuses, and for a path that holds a colon, which ssh reads as the end of the path.
  func forward(remote: String, local: String) throws {
    try control("forward", remote: remote, local: local, what: "the socket forward to \(config.name)")
  }

  /// Asks the current connection's ssh master to end the forward that `forward` began. It throws ssh's text when the
  /// master holds no such forward.
  func cancelForward(remote: String, local: String) throws {
    try control("cancel", remote: remote, local: local, what: "the cancel of the socket forward to \(config.name)")
  }

  /// Runs `ssh -O <command> -R <remote>:<local>` against the current connection's master.
  private func control(_ command: String, remote: String, local: String, what: String) throws {
    guard let path = resolvedControlPath else {
      throw APIError("\(config.name) is not connected, so sbd can't forward its socket")
    }
    for end in [remote, local] where end.contains(":") || !end.hasPrefix("/") {
      throw APIError("ssh can't forward the socket \(end): its path must be absolute and hold no colon")
    }
    let r = try runCommand(
      ssh,
      ["-T", "-O", command, "-R", "\(remote):\(local)", "-o", SSHOptions.controlPath(path), "--", destination],
      env: environment, timeout: HostTimeouts.sshHelperSeconds)
    guard r.status == 0 else { throw Self.failure(what, r) }
  }

  /// The open shell. It throws unless the link is `connected`.
  func shell() throws -> RemoteShell {
    try lock.withLock {
      guard current.state == .connected, let open else {
        throw notConnected
      }
      return open
    }
  }

  /// The caller holds the lock.
  private var notConnected: APIError {
    APIError("\(config.name) is not connected: its link is \(current.state.rawValue)")
  }

  /// Runs `body` with a shell of its own, which is a second session of the current connection's ssh master, and closes
  /// that shell. A command there does not wait for the one in `shell()`, and does not delay it. The end of that shell
  /// leaves the link as it is, and the end of the connection closes that shell.
  ///
  /// When that shell ends before its handshake, as when the host's ssh server allows no further session, nothing was
  /// sent there, and `body` runs with the connection's `shell()`. It throws, and does not run `body`, when the link is
  /// not `connected`, when it leaves the connection first, and when no handshake comes within `channelSeconds`.
  func withChannel<T>(_ body: (RemoteShell) throws -> T) throws -> T {
    let (route, shared, attempt) = try lock.withLock {
      guard let currentRoute, let open else { throw notConnected }
      return (currentRoute, open, generation)
    }
    func refused(_ reason: String) throws -> T {
      logLine("host \(config.name): a long command runs in the connection's shell, as no second one opened: \(reason)")
      return try body(shared)
    }
    let settled = DispatchSemaphore(value: 0)
    let ended = OSAllocatedUnfairLock(initialState: "")
    let channel: RemoteShell
    do {
      channel = try RemoteShell(
        executable: ssh, arguments: route.shellArguments, environment: environment,
        onReady: { _ in settled.signal() },
        onClose: { reason in
          ended.withLock { $0 = reason }
          settled.signal()
        })
    } catch {
      return try refused("\(error)")
    }
    defer {
      lock.withLock { channels.removeAll { $0 === channel } }
      channel.close()
    }
    let dropped = APIError("\(config.name)'s link dropped before the command was sent")
    let kept = lock.withLock {
      if attempt == generation { channels.append(channel) }
      return attempt == generation
    }
    guard kept else { throw dropped }
    let settledInTime = settled.wait(timeout: .now() + channelSeconds) == .success
    guard isCurrent(attempt) else { throw dropped }
    guard settledInTime else {
      throw APIError("\(config.name) opened no second session within \(Int(channelSeconds)) s")
    }
    guard channel.ready != nil else { return try refused(ended.withLock { $0 }) }
    return try body(channel)
  }

  /// Marks the link wanted and starts an attempt. It changes nothing on a link that is
  /// `connecting` or `connected`.
  func connect() {
    lock.withLock {
      switch current.state {
      case .connecting, .connected: return
      case .unreachable: current.failures = 0
      case .disconnected: break
      }
      begin(at: now())
    }
  }

  /// Ends ssh, fails each command in flight, and drops the retry.
  func disconnect() {
    let shells: [RemoteShell] = lock.withLock {
      guard current.state != .disconnected else { return [] }
      generation += 1
      current = Status(state: .disconnected, since: now(), failures: 0, connection: current.connection)
      return takeShells()
    }
    shells.forEach { $0.close() }
  }

  /// Forgets the shells of the attempt or connection that ended, and returns them. The caller holds the lock and closes
  /// them after it unlocks, because `close()` reports back to the link.
  private func takeShells() -> [RemoteShell] {
    defer {
      open = nil
      channels = []
    }
    return (open.map { [$0] } ?? []) + channels
  }

  /// Starts the next attempt when its time has come, and fails an attempt that is late.
  func poll(now: Int64) {
    var timedOut = false
    let shells: [RemoteShell] = lock.withLock {
      switch current.state {
      case .unreachable:
        if let retryAt = current.retryAt, now >= retryAt { begin(at: now) }
        return []
      case .connecting where now - current.since >= Self.attemptLimitMs:
        timedOut = true
        return failed("the host did not answer within \(Self.attemptLimitMs / 1000) s", at: now)
      case .connecting, .connected, .disconnected:
        return []
      }
    }
    if timedOut { logLine("host \(config.name): the attempt timed out") }
    shells.forEach { $0.close() }
  }

  /// The caller holds the lock.
  private func begin(at time: Int64) {
    generation += 1
    current.state = .connecting
    current.since = time
    current.retryAt = nil
    current.error = nil
    let attempt = generation
    queue.async { self.run(attempt) }
  }

  /// Moves the link to `unreachable` and returns the shells to close, as `takeShells` does.
  private func failed(_ reason: String, at time: Int64) -> [RemoteShell] {
    let stayedUp = current.state == .connected && time - current.since >= Self.stableMs
    current.failures = stayedUp ? 1 : current.failures + 1
    current.state = .unreachable
    current.since = time
    current.retryAt = time + retryDelayMs(failuresInARow: current.failures)
    current.error = reason
    current.lastFailure = reason
    generation += 1
    return takeShells()
  }

  /// Fails the attempt or connection, unless the link has moved on from it.
  private func fail(_ attempt: Int, _ reason: String) {
    var current = false
    let shells: [RemoteShell] = lock.withLock {
      current = attempt == generation
      return current ? failed(reason, at: now()) : []
    }
    if current { logLine("host \(config.name): \(reason)") }
    shells.forEach { $0.close() }
  }

  private func isCurrent(_ attempt: Int) -> Bool { lock.withLock { attempt == generation } }

  /// One attempt, on `queue`: the ControlPath steps, then ssh. `onReady` and `onClose` can run
  /// on any thread, also before `RemoteShell.init` returns.
  private func run(_ attempt: Int) {
    do {
      if let last = started {
        try waitForExit(last)
        started = nil
      }
      guard isCurrent(attempt) else { return }
      var program = stat()
      guard ssh.hasPrefix("/"), stat(ssh, &program) == 0, program.st_mode & S_IFMT == S_IFREG, access(ssh, X_OK) == 0
      else { throw APIError("ssh not found: \(ssh)") }
      let folder = try openSshFolder()
      defer { close(folder) }
      let socket = try resolveControlPath(inFolder: folder)
      guard isCurrent(attempt) else { return }
      let path = "\(home.sshFolder)/\(socket)"
      let claim = try ControlPathClaim.take(path, for: self)
      defer { claim.endStart() }
      try Self.removeStaleSocket(socket, inFolder: folder, path: path)
      let shell = try RemoteShell(
        executable: ssh,
        arguments: ["-M", "-T", "-o", SSHOptions.controlPath(path)] + Self.options.flatMap { ["-o", $0] }
          + ["--", destination, "exec", "/bin/sh"],
        environment: environment,
        onReady: { [weak self] _ in self?.queue.async { [weak self] in self?.checkControlSocket(attempt) } },
        onClose: { [weak self] reason in self?.fail(attempt, reason) })
      claim.started(shell)
      started = shell
      controlPath = path
      let current = lock.withLock {
        if attempt == generation { open = shell }
        return attempt == generation
      }
      if !current { shell.close() }
    } catch {
      fail(attempt, "\(error)")
    }
  }

  /// The last step of an attempt, on `queue`, after the handshake. A master that found its
  /// control path taken runs without a control socket, and this refuses it.
  private func checkControlSocket(_ attempt: Int) {
    guard isCurrent(attempt), let controlPath else { return }
    do {
      let r = try runCommand(
        ssh, ["-T", "-O", "check", "-o", SSHOptions.controlPath(controlPath), "--", destination],
        env: environment, timeout: HostTimeouts.sshHelperSeconds)
      guard r.status == 0 else { throw Self.failure("the control socket check", r) }
    } catch {
      fail(attempt, "\(error)")
      return
    }
    lock.withLock {
      guard attempt == generation, current.state == .connecting else { return }
      current.state = .connected
      current.lastFailure = nil
      current.since = now()
      current.connection += 1
      connectionId = UUID().uuidString
      connectedControlPath = controlPath
    }
  }

  /// An ssh master removes its control socket when it exits. A master that still runs could
  /// therefore remove the socket of the next one, so the next attempt waits for it. `close()`
  /// sends it SIGTERM a second after it closes its stdin.
  private func waitForExit(_ shell: RemoteShell) throws {
    shell.close()
    let deadline = Date().addingTimeInterval(Self.exitSeconds)
    while shell.isRunning {
      if Date() >= deadline { throw APIError("the last ssh process, pid \(shell.pid), has not exited") }
      Thread.sleep(forTimeInterval: 0.02)
    }
  }

  /// Creates `$SB_HOME/ssh` when it is missing and opens it. The caller closes the descriptor.
  private func openSshFolder() throws -> Int32 {
    let folder = home.sshFolder
    if folder.contains("%") {
      throw APIError("ssh reads a % in a control path as a token, and \(folder) holds one. Move Switchboard's folder")
    }
    if mkdir(folder, 0o700) != 0, errno != EEXIST {
      throw APIError("can't create \(folder): \(UnixSocket.errnoText())")
    }
    let descriptor = Foundation.open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else {
      throw APIError("\(folder) must be a folder and not a link: \(UnixSocket.errnoText())")
    }
    return descriptor
  }

  /// The name of the host's control socket in the open `$SB_HOME/ssh`. It throws when ssh uses another path than the
  /// one it gets, because two hosts could then share a socket.
  private func resolveControlPath(inFolder descriptor: Int32) throws -> String {
    let (connection, config) = try reportedSocketName(asking: "%C", inFolder: descriptor)
    let name = Self.socketName(connection: connection, config: config)
    let used = try reportedSocketName(asking: name, inFolder: descriptor).name
    guard used == name else {
      throw APIError(
        "\(ssh) uses the control path \(home.sshFolder)/\(used) and not \(home.sshFolder)/\(name), which Switchboard "
          + "gave it. A script that stands in for ssh must not set ControlPath")
    }
    return name
  }

  /// The socket name that `ssh -G` prints when it gets the control path `asked` in the open `$SB_HOME/ssh`, and all that
  /// it prints.
  private func reportedSocketName(asking asked: String, inFolder descriptor: Int32) throws -> (
    name: String, config: String
  ) {
    let folder = home.sshFolder
    let r = try runCommand(
      ssh, ["-T", "-G", "-o", SSHOptions.controlPath("\(folder)/\(asked)"), "--", destination], env: environment,
      timeout: HostTimeouts.sshHelperSeconds)
    guard r.status == 0 else { throw Self.failure("ssh -G", r) }
    let name = try Self.controlSocketName(inConfig: r.stdout, sshFolder: folder) { parent in
      var opened = stat()
      var named = stat()
      return fstat(descriptor, &opened) == 0 && lstat(parent, &named) == 0 && opened.st_dev == named.st_dev
        && opened.st_ino == named.st_ino
    }
    return (name, r.stdout)
  }

  /// The settings that can lead two hosts with one `%C` to different boxes.
  private static let routeSettings: Set<Substring> = [
    "proxycommand", "proxyjump", "addressfamily", "bindaddress", "bindinterface", "hostkeyalias",
  ]

  /// The name of the socket of a host with the `%C` hash `connection` and the output `config` of `ssh -G`. Hosts that
  /// can reach different boxes get different names. Two destinations for one box, such as `box` and `me@box`, get one
  /// name, so the second link refuses the socket of the first. Otherwise both would forward the box's `sbd.sock`.
  static func socketName(connection: String, config: String) -> String {
    let lines = config.split(whereSeparator: \.isNewline)
    func setting(_ line: Substring) -> Substring { line.prefix { $0 != " " } }
    var route = lines.filter { routeSettings.contains(setting($0)) }
    if route.isEmpty { return connection }
    // `%n` in a ProxyCommand is the host as the destination gives it, which `%C` leaves out.
    if route.contains(where: { setting($0) == "proxycommand" && $0.contains("%n") }) {
      route += lines.filter { setting($0) == "host" }
    }
    let text = ([Substring(connection)] + route).joined(separator: "\n")
    return Insecure.SHA1.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  /// The file name of the control path that `ssh -G` printed. It throws unless the output has
  /// one `controlpath` line, with no `%` left in it, that names a direct child of the ssh
  /// folder. `isSshFolder` says whether a path names that folder. ssh prints the folder in
  /// decomposed Unicode, so the link compares the folders themselves. The split is on the `/`
  /// byte, because a `/` before a combining mark is not the character `/`.
  static func controlSocketName(
    inConfig output: String, sshFolder: String, isSshFolder: (String) -> Bool
  ) throws -> String {
    let key = Array("controlpath ".utf8)
    let lines = output.utf8.split(separator: UInt8(ascii: "\n")).filter { $0.starts(with: key) }
    guard lines.count == 1, let path = lines.first?.dropFirst(key.count) else {
      throw APIError("ssh -G printed \(lines.isEmpty ? "no" : "more than one") controlpath line")
    }
    let text = String(decoding: path, as: UTF8.self)
    if path.contains(UInt8(ascii: "%")) { throw APIError("ssh left a % in the control path \(text)") }
    guard path.first == UInt8(ascii: "/"), let slash = path.lastIndex(of: UInt8(ascii: "/")) else {
      throw APIError("the control path \(text) is not a file in \(sshFolder)")
    }
    let parent = path[..<slash]
    let name = path[path.index(after: slash)...]
    guard !name.isEmpty, !name.elementsEqual(".".utf8), !name.elementsEqual("..".utf8),
      isSshFolder(String(decoding: parent, as: UTF8.self))
    else {
      throw APIError("the control path \(text) is not a file in \(sshFolder)")
    }
    return String(decoding: name, as: UTF8.self)
  }

  /// Unlinks a stale socket named `name` in the open folder. `path` is the name that messages
  /// show. Every step goes through the descriptor, so the folder cannot change between the
  /// checks and the unlink.
  static func removeStaleSocket(_ name: String, inFolder descriptor: Int32, path: String) throws {
    var info = stat()
    guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return }
      throw APIError("can't read \(path): \(UnixSocket.errnoText())")
    }
    guard info.st_mode & S_IFMT == S_IFSOCK else { throw APIError("\(path) exists and is not a socket") }
    switch hasOpenSocket(name, inFolder: descriptor) {
    case .some(false): break
    case .some(true): throw APIError("an ssh master that still runs has the control socket \(path)")
    case nil: throw APIError("can't tell whether an ssh master still has the control socket \(path)")
    }
    guard unlinkat(descriptor, name, 0) == 0 || errno == ENOENT else {
      throw APIError("can't remove \(path): \(UnixSocket.errnoText())")
    }
  }

  #if os(Linux)
    /// Connects the socket to the socket file `name` in the open folder. It returns 0 or the errno of the connect, and
    /// nil when it can't tell what the file is.
    ///
    /// Linux has no working folder per thread, and /proc/self/fd names the open folder instead. Linux also answers
    /// ECONNREFUSED for a file that is no socket, where macOS answers ENOTSOCK.
    private static func connect(_ descriptor: Int32, to name: String, inFolder folder: Int32) -> Int32? {
      var info = stat()
      guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFSOCK else {
        return nil
      }
      return try? UnixSocket.withAddress("/proc/self/fd/\(folder)/\(name)") { address, length in
        Foundation.connect(descriptor, address, length) == 0 ? 0 : errno
      }
    }
  #else
    /// Sets the calling thread's working folder to the descriptor's folder, and with -1 back to
    /// the process's. The SDK's headers do not declare it. It is nil when the system has none.
    private static let setThreadFolder: (@convention(c) (Int32) -> Int32)? =
      dlsym(UnsafeMutableRawPointer(bitPattern: -2), "pthread_fchdir_np").map {
        unsafeBitCast($0, to: (@convention(c) (Int32) -> Int32).self)
      }

    /// Connects the socket to the socket file `name` in the open folder. It returns 0 or the errno of the connect, and
    /// nil when it can't use the folder.
    ///
    /// A connect takes a path and no folder descriptor. So the thread's working folder becomes
    /// the open folder for the length of the connect, and the connect names the file alone.
    private static func connect(_ descriptor: Int32, to name: String, inFolder folder: Int32) -> Int32? {
      guard let setThreadFolder, setThreadFolder(folder) == 0 else { return nil }
      defer { _ = setThreadFolder(-1) }
      return try? UnixSocket.withAddress(name) { address, length in
        Foundation.connect(descriptor, address, length) == 0 ? 0 : errno
      }
    }
  #endif

  /// Whether a process still has a socket open that is bound to the socket file `name` in the
  /// open folder. It is false only for a file whose socket is closed, as a dead master leaves
  /// one, and nil when the answer is unknown, which includes a file that is gone.
  ///
  /// It connects a datagram socket, because the kernel answers that from the file alone:
  /// ECONNREFUSED when no socket is bound to it, EPROTOTYPE when a stream socket is. A stream
  /// connect proves nothing, because a listener whose accept queue is full, and a socket that
  /// is bound and does not listen yet, also answer it with ECONNREFUSED.
  static func hasOpenSocket(_ name: String, inFolder folder: Int32) -> Bool? {
    guard !name.utf8.contains(UInt8(ascii: "/")) else { return nil }
    let descriptor = socket(AF_UNIX, SOCK_DGRAM, 0)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    switch connect(descriptor, to: name, inFolder: folder) {
    case 0, EPROTOTYPE: return true
    case ECONNREFUSED: return false
    default: return nil
    }
  }

  private static func failure(_ what: String, _ r: CommandResult) -> APIError {
    APIError("\(what) failed: \(r.problem)")
  }
}

/// A link's hold on its control path. Two links of this process never use one path at once, so a command for one host
/// can't go through the master of another.
final class ControlPathClaim: @unchecked Sendable {
  private static let lock = NSLock()
  /// The last claim on each path. The lock guards it and every claim's state.
  nonisolated(unsafe) private static var claims: [String: ControlPathClaim] = [:]

  private let path: String
  private weak var link: HostLink?
  private let host: String
  private var starting = true
  private weak var shell: RemoteShell?

  private init(path: String, link: HostLink) {
    self.path = path
    self.link = link
    host = link.config.name
  }

  /// Claims `path` for `link`. It throws while another link starts or runs a master there. It also throws while that
  /// link still counts as connected, because a link learns late that its master ended.
  static func take(_ path: String, for link: HostLink) throws -> ControlPathClaim {
    try lock.withLock {
      if let last = claims[path], last.link !== link, last.isHeld {
        let advice = last.host == link.config.name ? "" : ". List each box only once in config.json"
        throw APIError("the connection of \(last.host) has the control socket \(path)\(advice)")
      }
      let claim = ControlPathClaim(path: path, link: link)
      claims[path] = claim
      return claim
    }
  }

  func started(_ shell: RemoteShell) { Self.lock.withLock { self.shell = shell } }

  func endStart() { Self.lock.withLock { starting = false } }

  private var isHeld: Bool { starting || shell?.isRunning == true || link?.resolvedControlPath == path }
}
