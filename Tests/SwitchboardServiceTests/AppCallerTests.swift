import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let work = "w1"
private let manager = "c1"
private let chat = "g1"

/// Pids that are in no ancestry of the test process. No test signals them.
private let unrelatedPane = 4242
private let unrelatedServer = 4343

private var myPid: Int { Int(getpid()) }

/// The test process's own audit token, as the kernel records it for a connection from this process.
func ownAuditToken() throws -> audit_token_t {
  var token = audit_token_t()
  var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
  let rc = withUnsafeMutablePointer(to: &token) {
    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
      task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
    }
  }
  try #require(rc == KERN_SUCCESS)
  return token
}

func tokenBytes(_ token: audit_token_t) -> [UInt8] { withUnsafeBytes(of: token) { Array($0) } }

extension Service {
  /// Whether `sender` finds the app for a request of an op that it places.
  func isApp(origin: RequestOrigin, caller: Caller) -> Bool {
    (try? sender(of: "group-add", origin: origin, caller: caller)) == .app
  }

  /// The request's arguments as `attributed` sets them for the sender that `sender` finds for `caller`, or the
  /// refusal that `attributed` gives. It runs off the state queue, as `route` runs them.
  func attributedArgs(_ op: String, _ args: JSON, origin: RequestOrigin = .mac, caller: Caller) throws -> JSON {
    try attributed(Request(op: op, args: args), by: try sender(of: op, origin: origin, caller: caller)).args
  }

  /// Points the code lookup at a new folder whose `Switchboard` the test process's token names, so the test process
  /// outside every pane is the app. It returns the folder for the caller to remove.
  func trustTestProcessAsTheApp() throws -> AppFolder {
    let folder = try AppFolder()
    appCode = FakeAppCode(appPath: folder.app, paths: [(try ownAuditToken(), folder.app)])
    return folder
  }
}

/// The test process as the app connects: its pid and its audit token.
var testProcessAsApp: Caller { .client(pid: Int(getpid()), auditToken: try? ownAuditToken()) }

/// A code lookup that answers from a table keyed by the token's bytes. A token that the table lacks has no code
/// path, as a token of a process that exited or exec'd has none. Every token but those in `dead` names a live
/// process.
struct FakeAppCode: AppCodeLookup {
  let appPath: String
  let paths: [[UInt8]: String]
  var dead: Set<[UInt8]> = []

  init(appPath: String, paths: [(audit_token_t, String)], dead: [audit_token_t] = []) {
    self.appPath = appPath
    self.paths = Dictionary(paths.map { (tokenBytes($0.0), $0.1) }) { first, _ in first }
    self.dead = Set(dead.map(tokenBytes))
  }

  func codePath(of token: audit_token_t) -> String? { paths[tokenBytes(token)] }
  func isLive(_ token: audit_token_t) -> Bool { !dead.contains(tokenBytes(token)) }
}

/// A folder under /tmp that stands for the bundle's Contents/MacOS and its neighbors. /tmp is a symlink to
/// /private/tmp, so a path through `path` reaches `real` only after symlinks resolve.
struct AppFolder {
  /// The folder as mkdtemp names it, below /tmp.
  let path: String
  /// The folder with every symlink resolved.
  let real: String

  /// The app beside sbd, with every symlink resolved, as sbd expects it.
  var app: String { "\(real)/MacOS/Switchboard" }

  init() throws {
    path = try makeShortTempFolder()
    real = try #require(realPath(path))
    let fm = FileManager.default
    for folder in ["MacOS", "MacOS2", "Other", "Links"] {
      try fm.createDirectory(atPath: "\(real)/\(folder)", withIntermediateDirectories: true)
    }
    for file in [
      "MacOS/Switchboard", "MacOS/sb", "MacOS/sbd", "MacOS/SwitchboardX", "MacOS/Switchboard.bak",
      "MacOS2/Switchboard",
    ] {
      try executable("\(real)/\(file)")
    }
    try fm.createSymbolicLink(atPath: "\(real)/Links/alias", withDestinationPath: "\(real)/MacOS/Switchboard")
    try fm.createSymbolicLink(atPath: "\(real)/Links/relative", withDestinationPath: "../MacOS/Switchboard")
    try fm.createSymbolicLink(atPath: "\(real)/LinkedMacOS", withDestinationPath: "\(real)/MacOS")
    try fm.createSymbolicLink(atPath: "\(real)/Other/Switchboard", withDestinationPath: "/usr/bin/true")
    try fm.createSymbolicLink(atPath: "\(real)/MacOS/Impostor", withDestinationPath: "\(real)/MacOS2/Switchboard")
  }

  private func executable(_ path: String) throws {
    try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: path))
    chmod(path, 0o755)
  }

  func remove() { try? FileManager.default.removeItem(atPath: real) }
}

/// A service with a work session, a Manager conversation, and a project chat whose panes run unrelated processes
/// under an unrelated tmux server. Its code lookup maps the test process's own token to the app beside sbd, so a
/// client that is the test process passes every guard of `isApp`. Each refusal test changes one thing.
private func withAppCaller(_ body: (Service, AppFolder, audit_token_t) throws -> Void) throws {
  try withService { service, _ in
    let folder = try AppFolder()
    defer { folder.remove() }
    let token = try ownAuditToken()
    service.queue.sync {
      for (id, kind) in [(work, SessionKind.work), (manager, .manager), (chat, .chat)] {
        service.entries[id] = Service.Entry(session: session(id, kind))
        for pane in [Pane.claude, .shell] {
          service.mac.snapshot.panes[service.paneName(id, pane)] = PaneRow(
            pid: unrelatedPane, dead: false, clients: 0, server: unrelatedServer)
        }
      }
      // `isApp` reads the installed snapshot, so it stays as the test sets it.
      service.mac.snapshot.taken = .max
    }
    service.appCode = FakeAppCode(appPath: folder.app, paths: [(token, folder.app)])
    try body(service, folder, token)
  }
}

private func me(_ token: audit_token_t) -> Caller { .client(pid: myPid, auditToken: token) }

/// The token with its pid version moved on, as the kernel records it for the same pid after an exec.
private func execd(_ token: audit_token_t) -> audit_token_t {
  var t = token
  t.val.7 &+= 1
  return t
}

/// The pid of a process that has exited.
private func exitedPid() throws -> Int {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
  try p.run()
  p.waitUntilExit()
  return Int(p.processIdentifier)
}

/// Stage 2 of the project write approval plan: `isApp` is true only for the `Switchboard` executable beside sbd,
/// run by a live process whose audit token sbd read at connect, outside every session pane, tracked run, and sbd's
/// tmux server. Each refusal test breaks one guard of a caller that otherwise passes.
@Suite struct AppCallerTests {
  // MARK: The caller that passes

  @Test func theAppBesideSbdOutsideEverySessionIsTheApp() throws {
    try withAppCaller { service, _, token in
      #expect(service.isApp(origin: .mac, caller: me(token)))
    }
  }

  // MARK: Origin and caller

  @Test func aRequestFromAHostIsNotTheApp() throws {
    try withAppCaller { service, _, token in
      #expect(!service.isApp(origin: .remote(.host("mini")), caller: me(token)))
    }
  }

  @Test func sbdItselfIsNotTheApp() throws {
    try withAppCaller { service, _, _ in
      #expect(!service.isApp(origin: .mac, caller: .inProcess))
    }
  }

  @Test func aClientWhoseAuditTokenSbdCouldNotReadIsNotTheApp() throws {
    try withAppCaller { service, _, _ in
      #expect(!service.isApp(origin: .mac, caller: .client(pid: myPid, auditToken: nil)))
    }
  }

  @Test func aClientWhosePidSbdCouldNotReadIsNotTheApp() throws {
    try withAppCaller { service, _, token in
      #expect(!service.isApp(origin: .mac, caller: .client(pid: nil, auditToken: token)))
    }
  }

  /// sbd can't walk the parents of a process that has exited, so it can't show that the client ran outside the
  /// sessions.
  @Test func aClientWhosePidNamesNoProcessIsNotTheApp() throws {
    try withAppCaller { service, _, token in
      let gone = try exitedPid()

      #expect(!service.isApp(origin: .mac, caller: .client(pid: gone, auditToken: token)))
    }
  }

  /// sbd can't show that the client runs outside the sessions when tmux can't list the panes.
  @Test func aClientWhosePanesSbdCouldNotReadIsNotTheApp() throws {
    let home = Home(path: try makeShortTempFolder())
    defer { try? FileManager.default.removeItem(atPath: home.path) }
    try Data(#"{"tmux": "/usr/bin/false"}"#.utf8).write(to: URL(fileURLWithPath: home.config))
    let service = try Service(home: home, sbPath: "/usr/bin/true")
    let folder = try AppFolder()
    defer { folder.remove() }
    let token = try ownAuditToken()
    service.appCode = FakeAppCode(appPath: folder.app, paths: [(token, folder.app)])
    try #require(service.buildSnapshot() == nil, "tmux lists the panes")

    let refusal = #expect(throws: APIError.self) {
      try service.sender(of: "group-add", origin: .mac, caller: me(token))
    }
    #expect(refusal?.description == Service.unreadPlaceRefusal)
    let terminal = Caller.client(pid: myPid, auditToken: nil)
    #expect(try service.sender(of: "group-add", origin: .mac, caller: terminal) == .unverified)
  }

  /// sbd can read a pid's parents only while they run. A parent that exits between two reads ends the walk early,
  /// and the client could then be below a pane that the walk never reached. The app is refused with a retry, and
  /// any other client is unverified.
  @Test func anAncestryThatStopsBeforeLaunchdIsNotTheApp() throws {
    try withAppCaller { service, _, token in
      let cut: Set<Int> = [myPid, Int(getppid())]
      try #require(!cut.contains(1))

      let refusal = #expect(throws: APIError.self) {
        try service.sender(of: "group-add", origin: .mac, caller: me(token)) { _ in cut }
      }
      #expect(refusal?.description == Service.unreadPlaceRefusal)
      let terminal = Caller.client(pid: myPid, auditToken: nil)
      #expect(try service.sender(of: "group-add", origin: .mac, caller: terminal) { _ in cut } == .unverified)
    }
  }

  // MARK: The audit token

  /// A process that connects and then execs the app keeps its pid, but the token from the connect no longer names
  /// a live process.
  @Test func aStaleAuditTokenIsNotTheApp() throws {
    try withAppCaller { service, _, token in
      #expect(!service.isApp(origin: .mac, caller: me(execd(token))))
    }
  }

  // MARK: The code's path

  /// Paths that are not the app beside sbd: its siblings, names that start with the app's name, a folder whose name
  /// starts with sbd's folder's name, a symlink named `Switchboard` to another program, a symlink beside the app to
  /// another `Switchboard`, the folder itself, and a system program.
  @Test(arguments: [
    "MacOS/sb", "MacOS/sbd", "MacOS/SwitchboardX", "MacOS/Switchboard.bak", "MacOS2/Switchboard", "Other/Switchboard",
    "MacOS/Impostor", "MacOS", "/usr/bin/true",
  ])
  func aCodePathOtherThanTheAppBesideSbdIsNotTheApp(_ relative: String) throws {
    try withAppCaller { service, folder, token in
      let path = relative.hasPrefix("/") ? relative : "\(folder.path)/\(relative)"
      service.appCode = FakeAppCode(appPath: folder.app, paths: [(token, path)])

      #expect(!service.isApp(origin: .mac, caller: me(token)), "\(path)")
    }
  }

  /// A client whose executable is gone, when the app beside sbd is missing too. The two paths are the same text, but
  /// neither names a file.
  @Test func aMissingCodePathIsNotAMissingApp() throws {
    try withAppCaller { service, folder, token in
      let gone = "\(folder.real)/MacOS/Gone"
      service.appCode = FakeAppCode(appPath: gone, paths: [(token, gone)])

      #expect(!service.isApp(origin: .mac, caller: me(token)))
    }
  }

  /// Paths that reach the app beside sbd once symlinks resolve: through /tmp, through a symlink to the app, through
  /// a relative symlink, through a symlink to its folder, and through a `..`.
  @Test(arguments: [
    "MacOS/Switchboard", "Links/alias", "Links/relative", "LinkedMacOS/Switchboard", "Other/../MacOS/Switchboard",
  ])
  func aCodePathThatResolvesToTheAppBesideSbdIsTheApp(_ relative: String) throws {
    try withAppCaller { service, folder, token in
      let path = "\(folder.path)/\(relative)"
      service.appCode = FakeAppCode(appPath: folder.app, paths: [(token, path)])

      #expect(service.isApp(origin: .mac, caller: me(token)), "\(path)")
    }
  }

  // MARK: Where the client runs

  /// A client below a pane of any session kind, whether the pane runs the client itself or one of its parents.
  @Test(arguments: [work, manager, chat], [Pane.claude, .shell])
  func aClientBelowASessionPaneIsNotTheApp(_ id: String, _ pane: Pane) throws {
    for paneProcess in [myPid, Int(getppid())] {
      try withAppCaller { service, _, token in
        service.queue.sync {
          service.mac.snapshot.panes[service.paneName(id, pane)] = PaneRow(
            pid: paneProcess, dead: false, clients: 0, server: unrelatedServer)
        }

        #expect(!service.isApp(origin: .mac, caller: me(token)), "pane process \(paneProcess)")
      }
    }
  }

  /// A script or headless run of a session's schedule runs outside every pane.
  @Test(arguments: [work, "gone"])
  func aClientBelowATrackedRunIsNotTheApp(_ owner: String) throws {
    try withAppCaller { service, _, token in
      let start = try #require(ProcessTable.readLocal().row(myPid)?.startTime)
      service.queue.sync { service.runsInFlight["s1"] = RunInFlight(session: owner, pid: myPid, start: start) }

      #expect(!service.isApp(origin: .mac, caller: me(token)))
    }
  }

  /// A program that a session starts with `tmux new-window` runs below sbd's tmux server and outside every pane.
  @Test func aClientBelowSbdsTmuxServerIsNotTheApp() throws {
    try withAppCaller { service, _, token in
      service.queue.sync {
        service.mac.snapshot.panes[service.paneName(work, .claude)] = PaneRow(
          pid: unrelatedPane, dead: false, clients: 0, server: Int(getppid()))
      }

      #expect(!service.isApp(origin: .mac, caller: me(token)))
    }
  }
}
