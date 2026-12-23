import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// `OrphanTrees` decides which processes a worktree delete stops whoever started them. Each refusal test starts from
/// a tmux server that sbd may stop and breaks one condition. The server created the terminal of its pane, and neither
/// holds the session's id.
@Suite struct OrphanTreesTests {
  private static let created: Int64 = 1_700_000_000_000
  private static let after = created * 1000 + 5_000_000
  private static let server = 100
  private static let pane = 101
  private static let other = 500
  private static let paneTerminal: Int32 = 0x1000_0005
  private static let userTerminal: Int32 = 0x1000_0009
  private static let testSession = ProcessTable.Environment.readable(["PATH=/bin", "SB_SESSION_ID=s1"])

  /// A server and its pane, and the inputs that a test changes.
  private struct Scene {
    var users = [FolderUser(pid: server, use: .workingFolder, path: "/w")]
    var rows = [
      ProcessRow(pid: server, ppid: 1, pgid: server, startTime: after, tty: ProcessRow.noTerminal),
      ProcessRow(pid: pane, ppid: server, pgid: pane, startTime: after + 1, tty: paneTerminal),
    ]
    var before: [ProcessRow]?
    var links: [Int: ProcessLinks] = [
      server: ProcessLinks(created: [paneTerminal]), pane: ProcessLinks(opened: [paneTerminal]),
    ]
    var environments: [Int: ProcessTable.Environment] = [:]
    var argv: [Int: [String]] = [:]
    var recorded: [Int: Int64] = [:]
    var sparing: Set<Int> = []
    var caller: Set<Int> = []
    var servers: Set<Int> = []
    var apps: Set<Int> = []
    var stopsOrphans = true

    /// Adds a process outside the tree.
    mutating func add(_ pid: Int, ppid: Int = 1, tty: Int32? = ProcessRow.noTerminal, _ held: ProcessLinks?) {
      rows.append(ProcessRow(pid: pid, ppid: ppid, pgid: pid, startTime: after, tty: tty))
      links[pid] = held
    }

    func classify() -> SessionProcesses {
      SessionProcesses.classify(
        users: users, before: ProcessTable(nativeRows: before ?? rows), table: ProcessTable(nativeRows: rows),
        recorded: recorded, sessionId: "swb_k92d2", startedSince: created, sparing: sparing, caller: caller,
        orphans: stopsOrphans
          ? OrphanTrees.Rule(
            otherSessions: ["swb_other"], servers: servers, links: { links[$0.pid] }, isApp: apps.contains) : nil,
        environment: { environments[$0] ?? testSession }, argv: { argv[$0] ?? ["tmux"] })
    }
  }

  private func expectStops(
    _ scene: Scene, _ pids: Set<Int> = [server, pane], sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let result = scene.classify()
    #expect(Set(result.own.keys) == pids, sourceLocation: sourceLocation)
    #expect(result.foreign.isEmpty, "\(result.foreign)", sourceLocation: sourceLocation)
  }

  /// The delete must refuse for the server, with this reason, and count no process of its tree as the session's own.
  private func expectKeeps(
    _ scene: Scene, _ reason: SessionProcesses.Reason, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let result = scene.classify()
    #expect(result.own.isEmpty, "\(result.own)", sourceLocation: sourceLocation)
    let found = result.foreign.first { $0.pid == Self.server }?.reason
    #expect(found == reason, "\(String(describing: found))", sourceLocation: sourceLocation)
  }

  // MARK: Stopped

  @Test func aServerWhosePaneHasATerminalThatTheServerCreatedIsStopped() { expectStops(Scene()) }

  @Test func aPaneThatAlsoWorksInTheFolderIsStoppedWithItsServer() {
    var scene = Scene()
    scene.users.append(FolderUser(pid: Self.pane, use: .workingFolder, path: "/w"))
    expectStops(scene)
  }

  /// By the rules for the session's own processes, the pane is a root whose terminal nothing below it created.
  @Test func aPaneWithTheSessionsIdIsStoppedWithItsServer() {
    var scene = Scene()
    scene.users.append(FolderUser(pid: Self.pane, use: .workingFolder, path: "/w"))
    scene.environments[Self.pane] = .readable(["SB_SESSION_ID=swb_k92d2"])
    expectStops(scene)
  }

  @Test(arguments: [
    ProcessTable.Environment.hidden, .readable(["PATH=/bin"]), .readable(["SB_SESSION_ID=swb_k92d2"]),
  ])
  func aServerIsStoppedWhateverStartedIt(environment: ProcessTable.Environment) {
    var scene = Scene()
    scene.environments = [Self.server: environment, Self.pane: .hidden]
    expectStops(scene)
  }

  /// The process left its server, so launchd adopted it, and it kept the terminal that the server created.
  @Test func anOrphanWithTheTerminalOfAnotherStoppedTreeIsStopped() {
    var scene = Scene()
    scene.add(Self.other, tty: Self.paneTerminal, ProcessLinks(opened: [Self.paneTerminal]))
    scene.users.append(FolderUser(pid: Self.other, use: .workingFolder, path: "/w"))
    expectStops(scene, [Self.server, Self.pane, Self.other])
  }

  @Test func aZombieInTheTreeKeepsNothing() {
    var scene = Scene()
    scene.rows.append(ProcessRow(pid: 102, ppid: Self.server, pgid: 102, startTime: 0, isZombie: true))
    expectStops(scene)
  }

  @Test func aTreeConnectedToADaemonWithoutATerminalIsStopped() {
    var scene = Scene()
    scene.links[Self.pane]?.peers = [7]
    scene.add(Self.other, ProcessLinks(sockets: [7]))
    expectStops(scene)
  }

  @Test func aTreeWhoseProcessesAreConnectedToEachOtherIsStopped() {
    var scene = Scene()
    scene.links[Self.server]?.sockets = [7]
    scene.links[Self.server]?.peers = [8]
    scene.links[Self.pane]?.sockets = [8]
    scene.links[Self.pane]?.peers = [7]
    expectStops(scene)
  }

  /// sbd only lacks proof that nobody uses the tree, so the session's id still makes it the session's own. The scene
  /// has no pane, because a pane's terminal keeps the tree by the rules for the session's own processes.
  private func ownServer(_ change: (inout Scene) -> Void) -> Scene {
    var scene = Scene()
    scene.rows.removeLast()
    scene.environments[Self.server] = .readable(["SB_SESSION_ID=swb_k92d2"])
    change(&scene)
    return scene
  }

  @Test func theSessionsOwnTreeWhoseOpenFilesSbdCantReadIsStopped() {
    expectStops(ownServer { $0.links[Self.server] = nil }, [Self.server])
  }

  @Test func theSessionsOwnTreeConnectedToAProcessThatSbdCantReadIsStopped() {
    let scene = ownServer {
      $0.links[Self.server]?.peers = [7]
      $0.add(Self.other, nil)
    }
    expectStops(scene, [Self.server])
  }

  @Test func theSessionsOwnAppIsStopped() { expectStops(ownServer { $0.apps = [Self.server] }, [Self.server]) }

  /// Why sbd lacks proof about a tree, on a process below the server or on the server's use of the folder.
  private enum Doubt: CaseIterable {
    case none, app, files, emptied, environment, sshMaster, older, openFile, startedDuringRead
  }

  /// What shows that somebody uses the tree.
  private enum Usage: CaseIterable {
    case none, clientTerminal, connectedTerminal, otherSession, spared
  }

  /// The server has the session's id, so the rules for the session's own processes claim it. A doubt alone doesn't
  /// change that, and a user of the tree does whatever the doubt is.
  @Test(arguments: Doubt.allCases, Usage.allCases)
  private func theSessionsOwnTreeIsKeptOnlyWhileSomebodyUsesIt(doubt: Doubt, usage: Usage) {
    let child = 102
    let user = 103
    var scene = ownServer { _ in }
    scene.add(child, ppid: Self.server, ProcessLinks())
    switch doubt {
    case .none: break
    case .app: scene.apps = [child]
    case .files: scene.links[child] = nil
    case .emptied: scene.environments[child] = .readable([])
    case .environment: scene.environments[child] = .unreadable
    case .sshMaster: scene.argv[child] = ["ssh: /tmp/s [mux]"]
    case .older: scene.rows[1].startTime = Self.created * 1000 - 1
    case .openFile: scene.users = [FolderUser(pid: Self.server, use: .openFile, path: "/w/a")]
    case .startedDuringRead:
      // The record of the pane's processes makes the server the session's own, although the earlier read lacks it.
      scene.before = [scene.rows[1]]
      scene.recorded = [Self.server: Self.after]
    }
    let reason: SessionProcesses.Reason
    switch usage {
    case .none:
      let result = scene.classify()
      #expect(result.own[Self.server] != nil)
      #expect(!result.foreign.contains { $0.pid == Self.server })
      return
    case .clientTerminal:
      scene.links[Self.server]?.opened = [Self.userTerminal]
      reason = .terminal
    case .connectedTerminal:
      scene.links[Self.server]?.peers = [7]
      scene.add(Self.other, ppid: 400, tty: Self.userTerminal, ProcessLinks(sockets: [7]))
      reason = .connected
    case .otherSession:
      scene.add(user, ppid: Self.server, ProcessLinks())
      scene.environments[user] = .readable(["SB_SESSION_ID=swb_other"])
      reason = .otherSession("swb_other")
    case .spared:
      scene.add(user, ppid: Self.server, ProcessLinks())
      scene.sparing = [user]
      reason = .spared
    }
    expectKeeps(scene, reason)
  }

  // MARK: Kept

  /// A windowed app that a shell in the folder left behind has no terminal and may have no socket.
  @Test(arguments: [server, pane])
  func aTreeWithAnAppIsKept(pid: Int) {
    var scene = Scene()
    scene.apps = [pid]
    expectKeeps(scene, .app)
  }

  @Test func nothingIsStoppedByThisRuleUnlessTheFolderIsDeleted() {
    var scene = Scene()
    scene.stopsOrphans = false
    expectKeeps(scene, .otherSession("s1"))
  }

  /// tmux passes the terminal of an attached client to the server.
  @Test(arguments: [testSession, .readable(["SB_SESSION_ID=swb_k92d2"]), .hidden])
  func aServerWithAnAttachedClientIsKept(environment: ProcessTable.Environment) {
    var scene = Scene()
    scene.environments[Self.server] = environment
    scene.links[Self.server]?.opened = [Self.userTerminal]
    expectKeeps(scene, .terminal)
  }

  /// The panes of the server have exited, so only the client's terminal shows a user.
  @Test func aServerWithoutPanesAndWithTheSessionsIdIsKeptWhileAClientIsAttached() {
    var scene = Scene()
    scene.rows.removeLast()
    scene.environments[Self.server] = .readable(["SB_SESSION_ID=swb_k92d2"])
    scene.links[Self.server] = ProcessLinks(opened: [Self.userTerminal])
    expectKeeps(scene, .terminal)
  }

  @Test func aTreeWithTheUsersTerminalIsKept() {
    var scene = Scene()
    scene.rows[1].tty = Self.userTerminal
    expectKeeps(scene, .terminal)
  }

  /// The other tree created the terminal, and a file of the folder that it has open keeps it.
  @Test func aTreeWhoseTerminalAKeptTreeCreatedIsKept() {
    var scene = Scene()
    scene.links[Self.server]?.created = []
    scene.add(Self.other, ProcessLinks(created: [Self.paneTerminal]))
    scene.users.append(FolderUser(pid: Self.other, use: .openFile, path: "/w/a"))
    expectKeeps(scene, .terminal)
  }

  /// Dropping the other tree for its own terminal takes away the terminal that this tree relies on.
  @Test func aRefusalOfOneTreeReachesTheTreeWhoseTerminalItCreated() {
    var scene = Scene()
    scene.links[Self.server]?.created = []
    scene.add(Self.other, tty: Self.userTerminal, ProcessLinks(created: [Self.paneTerminal]))
    scene.users.append(FolderUser(pid: Self.other, use: .workingFolder, path: "/w"))
    expectKeeps(scene, .terminal)
  }

  @Test(arguments: [testSession, .readable(["SB_SESSION_ID=swb_k92d2"])])
  func aTreeConnectedToAProcessWithATerminalIsKept(environment: ProcessTable.Environment) {
    var scene = Scene()
    scene.environments[Self.server] = environment
    scene.links[Self.server]?.peers = [7]
    scene.add(Self.other, ppid: 400, tty: Self.userTerminal, ProcessLinks(sockets: [7]))
    expectKeeps(scene, .connected)
  }

  @Test func aTreeConnectedToAKeptTreeIsKept() {
    var scene = Scene()
    scene.links[Self.server]?.peers = [7]
    scene.add(Self.other, ProcessLinks(opened: [Self.userTerminal], sockets: [7]))
    scene.users.append(FolderUser(pid: Self.other, use: .workingFolder, path: "/w"))
    expectKeeps(scene, .connected)
  }

  /// The server started after sbd recorded its panes.
  @Test func aTreeOfSbdsOwnTmuxServerIsKept() {
    var scene = Scene()
    scene.servers = [Self.server]
    expectKeeps(scene, .spared)
  }

  @Test func aTreeConnectedToAProcessThatSbdCantReadIsKept() {
    var scene = Scene()
    scene.links[Self.server]?.peers = [7]
    scene.add(Self.other, nil)
    expectKeeps(scene, .connected)
  }

  @Test(arguments: [server, pane])
  func aTreeWhoseOpenFilesSbdCantReadIsKept(pid: Int) {
    var scene = Scene()
    scene.links[pid] = nil
    expectKeeps(scene, .unreadableFiles)
  }

  @Test(arguments: [server, pane])
  func aTreeWithARowWithoutATerminalDeviceIsKept(pid: Int) {
    var scene = Scene()
    scene.rows[pid - Self.server].tty = nil
    expectKeeps(scene, .unreadableFiles)
  }

  @Test(arguments: [server, pane])
  func aTreeWhoseEnvironmentTheKernelRefusesIsKept(pid: Int) {
    var scene = Scene()
    scene.environments[pid] = .unreadable
    expectKeeps(scene, .unreadable)
  }

  @Test(arguments: [server, pane])
  func aTreeWithAnEmptiedEnvironmentIsKept(pid: Int) {
    var scene = Scene()
    scene.environments[pid] = .readable([])
    expectKeeps(scene, .notStartedBySession)
  }

  @Test(arguments: [server, pane])
  func aTreeWithAProcessOfAnotherSessionOfThisSbdIsKept(pid: Int) {
    var scene = Scene()
    scene.environments[pid] = .readable(["SB_SESSION_ID=swb_other"])
    expectKeeps(scene, .otherSession("swb_other"))
  }

  /// The first is a time before the session, and the second is a start time that sbd couldn't read.
  @Test(arguments: [server, pane], [created * 1000 - 1, 0])
  func aTreeWithAProcessThatDidNotStartAfterTheSessionIsKept(pid: Int, startTime: Int64) {
    var scene = Scene()
    scene.rows[pid - Self.server].startTime = startTime
    let result = scene.classify()
    #expect(result.own.isEmpty)
    #expect(result.foreign.contains { $0.pid == Self.server })
  }

  @Test(arguments: [FolderUse.openFile, .program])
  func aTreeWhoseRootOnlyUsesAFileOfTheFolderIsKept(use: FolderUse) {
    var scene = Scene()
    scene.users = [FolderUser(pid: Self.server, use: use, path: "/w/a")]
    expectKeeps(scene, .onlyThrough(use))
  }

  /// A terminal app has pid 1 as its parent and created the terminal of each shell below it. Only the shell works in
  /// the folder.
  @Test func aShellOfATerminalAppIsKeptWithTheApp() {
    var scene = Scene()
    scene.users = [FolderUser(pid: Self.pane, use: .workingFolder, path: "/w")]

    let result = scene.classify()

    #expect(result.own.isEmpty)
    #expect(result.foreign.map(\.pid) == [Self.pane])
    #expect(result.foreign.map(\.reason) == [.liveParent(Self.server)])
  }

  @Test func aTreeWithALiveParentIsKept() {
    var scene = Scene()
    scene.rows[0].ppid = Self.other
    scene.add(Self.other, ProcessLinks())
    expectKeeps(scene, .liveParent(Self.other))
  }

  /// sbd's tmux server is spared, and so is each pane. Neither is stopped with a tree that it is part of.
  @Test(arguments: [server, pane])
  func aTreeWithASparedProcessIsKept(pid: Int) {
    var scene = Scene()
    scene.sparing = [pid]
    expectKeeps(scene, .spared)
  }

  @Test(arguments: [server, pane])
  func aTreeThatSentTheRequestIsKept(pid: Int) {
    var scene = Scene()
    scene.caller = [pid]
    expectKeeps(scene, .sentThisRequest)
  }

  @Test func aTreeWithAnSSHMasterIsKept() {
    var scene = Scene()
    scene.argv[Self.pane] = ["ssh: /tmp/s [mux]"]
    expectKeeps(scene, .sshMaster)
  }

  @Test func aTreeWhoseRootTheEarlierReadDoesNotListIsKept() {
    var scene = Scene()
    scene.before = [scene.rows[1]]
    expectKeeps(scene, .startedDuringRead)
  }

  @Test func anEmptyTableKeepsEverything() {
    var scene = Scene()
    scene.rows = []
    expectKeeps(scene, .unreadable)
  }
}

/// `Processes.links(of:)` on real terminals and sockets of this process.
@Suite struct ProcessLinksTests {
  private func ownRow() throws -> ProcessRow { try #require(ProcessTable.readLocal().row(Int(getpid()))) }

  private func device(_ fd: Int32) -> Int32 {
    var info = stat()
    return fstat(fd, &info) == 0 ? info.st_rdev : 0
  }

  @Test func bothEndsOfATerminalNameTheSameDevice() throws {
    var master: Int32 = -1
    var terminal: Int32 = -1
    try #require(openpty(&master, &terminal, nil, nil, nil) == 0)
    let expected = device(terminal)

    let both = try #require(Processes.links(of: try ownRow()))
    close(terminal)
    let onlyMaster = try #require(Processes.links(of: try ownRow()))
    close(master)

    #expect(both.created.contains(expected))
    #expect(both.opened.contains(expected))
    #expect(onlyMaster.created.contains(expected))
  }

  @Test func connectedSocketsNameEachOther() throws {
    let idsBefore = try #require(Processes.links(of: try ownRow())).sockets
    var pair: [Int32] = [-1, -1]
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    defer { pair.forEach { close($0) } }

    let links = try #require(Processes.links(of: try ownRow()))

    #expect(links.sockets.subtracting(idsBefore).intersection(links.peers).count >= 2)
  }

  /// sbd can't read these daemons, so their sockets would keep every tree that resolves a name or logs.
  @Test(arguments: ["/var/run/mDNSResponder", "/var/run/syslog"])
  func aSocketToASystemDaemonNamesNoPeer(path: String) throws {
    let fd = socket(AF_UNIX, path.hasSuffix("syslog") ? SOCK_DGRAM : SOCK_STREAM, 0)
    try #require(fd >= 0)
    defer { close(fd) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    try #require(connected == 0, "connect: \(errno)")
    guard case .read(let info) = Processes.fdInfo(getpid(), fd, PROC_PIDFDSOCKETINFO, socket_fdinfo()) else {
      Issue.record("the kernel gave no socket info")
      return
    }
    let peer = info.psi.soi_proto.pri_un.unsi_conn_so
    try #require(peer != 0)

    let links = try #require(Processes.links(of: try ownRow()))

    #expect(links.sockets.contains(info.psi.soi_so))
    #expect(!links.peers.contains(peer))
  }

  @Test func aProcessWithoutWindowsIsNoApp() { #expect(!Processes.isApp(1)) }

  /// launchd belongs to root, so the kernel refuses to list its files.
  @Test func anotherUsersProcessGivesNothing() throws {
    let launchd = try #require(ProcessTable.readLocal().row(1))
    #expect(Processes.links(of: launchd) == nil)
  }

  @Test func aRowWhosePidNamesAnotherProcessNowGivesNothing() throws {
    var row = try ownRow()
    row.startTime -= 1
    #expect(Processes.links(of: row) == nil)
  }
}
