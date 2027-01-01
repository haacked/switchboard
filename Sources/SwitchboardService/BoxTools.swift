import Foundation
import SwitchboardCore

/// The coder and hogli commands that sbd runs on this Mac for its hogli hosts. A `Service` gets `refusing` unless
/// sbd's main passes `real`, so a test that builds a `Service` never reaches a real devbox.
public struct BoxTools: Sendable {
  /// `coder list -o json`, parsed.
  var list: @Sendable () throws -> [CoderWorkspace]
  /// Runs hogli with the arguments, stdin from /dev/null, and returns how it exited.
  var start: @Sendable ([String]) throws -> CommandResult
  /// `coder whoami`: the first line it prints, or its error when Coder has no login or can't be reached.
  var whoami: @Sendable () throws -> String = { throw BoxTools.refusal }
  /// `coder users show me -o json`: the user name of Coder's login.
  var me: @Sendable () throws -> String = { throw BoxTools.refusal }

  private static let refusal = APIError("this process runs no coder or hogli")

  public static let refusing = BoxTools(list: { throw refusal }, start: { _ in throw refusal })

  /// The tools that config.json's `coder` and `hogli` name. Each call finds its command again, so a tool that
  /// the user installs later is found.
  public static func real(_ config: Config) -> BoxTools {
    let coder = config.coder
    let hogli = config.hogli
    let coderRun: @Sendable ([String], String, Double) throws -> CommandResult = { args, what, timeout in
      let r = try runCommand(try find(coder, "coder"), args, timeout: timeout)
      guard r.status == 0, !r.timedOut else { throw APIError("\(what) failed: \(r.problem)") }
      return r
    }
    return BoxTools(
      list: {
        let r = try coderRun(["list", "-o", "json"], "coder list", HostTimeouts.coderSeconds)
        return try CoderWorkspace.parse(Data(r.stdout.utf8))
      },
      start: { argv in
        // PostHog's bin/hogli finds its checkout from the path that runs it, so a link on PATH runs its target.
        let path = URL(fileURLWithPath: try find(hogli, "hogli")).resolvingSymlinksInPath().path
        let folder = try manifestFolder(of: path, environment: ProcessInfo.processInfo.environment)
        return try runCommand(path, argv, timeout: HostTimeouts.boxStartSeconds, cwd: folder)
      },
      whoami: {
        oneLine(try coderRun(["whoami"], "coder whoami", HostTimeouts.coderSeconds).stdout, max: 200)
      },
      me: {
        let r = try coderRun(["users", "show", "me", "-o", "json"], "coder users show me", HostTimeouts.coderSeconds)
        guard let name = JSON.parse(r.stdout)?["username"]?.string, !name.isEmpty else {
          throw APIError("coder users show me printed no username")
        }
        return name
      })
  }

  /// The folder that holds `hogli.yaml` above the hogli executable at `path`, which sbd runs hogli in. hogli finds
  /// `devbox:start` in that manifest by walking up from its working folder, and sbd's own working folder is outside
  /// any checkout. The walk starts at the executable's real path, so a link on PATH finds its checkout. It returns
  /// nil when `HOGLI_MANIFEST` names a file, which hogli then reads. It throws when `HOGLI_MANIFEST` names no file,
  /// which hogli refuses, and when no folder above the executable holds a manifest.
  static func manifestFolder(of path: String, environment: [String: String]) throws -> String? {
    if let manifest = environment["HOGLI_MANIFEST"], !manifest.isEmpty {
      // hogli reads a relative path from its working folder, which is sbd's when hogli runs without a folder.
      var isFolder: ObjCBool = false
      guard FileManager.default.fileExists(atPath: manifest, isDirectory: &isFolder), !isFolder.boolValue else {
        throw APIError("HOGLI_MANIFEST names \(manifest), which is not a file, so hogli can't find devbox:start")
      }
      return nil
    }
    var folder = URL(fileURLWithPath: path).resolvingSymlinksInPath().deletingLastPathComponent()
    while true {
      if FileManager.default.fileExists(atPath: folder.appendingPathComponent("hogli.yaml").path) { return folder.path }
      let parent = folder.deletingLastPathComponent()
      if parent.path == folder.path {
        throw APIError(
          "no folder above \(path) holds hogli.yaml, so hogli can't find devbox:start. Set hogli in config.json to "
            + "bin/hogli of your PostHog checkout")
      }
      folder = parent
    }
  }

  private static func find(_ command: String, _ name: String) throws -> String {
    guard let path = findExecutable(command) else { throw APIError("\(name) not found: \(command)") }
    return path
  }
}

/// The last read of `coder list`, which every hogli site shares. A read is fresh for `freshMs` of sbd's clock.
final class CoderList: @unchecked Sendable {
  struct Read {
    /// When the read started.
    var at: Int64
    var workspaces: [CoderWorkspace]?
    /// Why the read failed, when it did.
    var error: String?
    /// When the read ended, or nil before it ended.
    var ended: Int64?

    func workspace(_ name: String) -> CoderWorkspace? { workspaces?.first { $0.name == name } }

    /// The workspace's status as `HostStatus.box` shows it.
    func status(of workspace: String) -> String {
      error != nil ? "unread" : self.workspace(workspace)?.status ?? "absent"
    }

    /// Whether the read is fresh: `freshMs` from its start, or with `forBox` `boxConnectMs` from its end.
    func isFresh(now: Int64, forBox: Bool = false) -> Bool {
      forBox ? now - (ended ?? at) < CoderList.boxConnectMs : now - at < CoderList.freshMs
    }
  }

  static let freshMs: Int64 = 30_000
  /// How long after a read ends a per-session box's link may connect on it. ssh reaches the box by its name, and
  /// another workspace can take the name after the read.
  static let boxConnectMs: Int64 = 5_000
  /// The statuses of a box that hogli starts.
  static let startable: Set<String> = ["stopped", "failed", "canceled"]

  private let lock = NSLock()
  private var last: Read?
  private var reading = false

  var read: Read? { lock.withLock { last } }

  /// Keeps the read unless the list holds one that started later.
  func keep(_ read: Read) {
    lock.withLock { if read.at >= last?.at ?? .min { last = read } }
  }

  /// Whether the list holds a read that is fresh, as `Read.isFresh` says.
  func isFresh(now: Int64, forBox: Bool = false) -> Bool { read?.isFresh(now: now, forBox: forBox) ?? false }

  /// The workspace's status as `HostStatus.box` shows it, or nil before the first read.
  func status(of workspace: String) -> String? { read?.status(of: workspace) }

  /// The workspace as a fresh read lists it, or nil when the read is not fresh, as `isFresh` says, or lacks it.
  func freshWorkspace(_ workspace: String, now: Int64, forBox: Bool = false) -> CoderWorkspace? {
    guard isFresh(now: now, forBox: forBox) else { return nil }
    return read?.workspace(workspace)
  }

  /// Takes the one background read. It returns false while another runs, and with `unlessFreshAt` also while the
  /// list holds a read that is fresh at that time. `release` ends it.
  func claim(unlessFreshAt now: Int64? = nil) -> Bool {
    lock.withLock {
      if reading { return false }
      if let now, last?.isFresh(now: now) == true { return false }
      reading = true
      return true
    }
  }

  func release() { lock.withLock { reading = false } }
}
