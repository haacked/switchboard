import Foundation

public enum HostKind: String, Codable, Sendable { case hogli, ssh }
public enum HostLayout: String, Codable, Sendable { case shared, perSession }

/// An entry of `hosts` in config.json that breaks a rule.
public struct InvalidHost: Equatable, Sendable {
  /// The entry's kind when its `kind` names one.
  public var kind: HostKind?
  public var problem: String
}

/// A remote machine from `hosts` in config.json.
public struct HostConfig: Codable, Equatable, Sendable {
  public var name: String
  public var kind: HostKind
  public var layout: HostLayout
  public var workspace: String?
  public var destination: String?
  public var region: String?
  public var repos: [String: String]
  public var worktreeRoot: String
  public var liveCap: Int?
  public var account: String?
  public var autoStart: Bool
  public var linkIdleSeconds: Int
  /// The claude command on the host, as the top-level `claude` key names it on this Mac.
  public var claude: String?
  /// The tmux program on the host.
  public var tmux: String?
  /// The shell that the host's panes run.
  public var shell: String?

  private static let regions = ["us-east-1", "eu-central-1"]

  /// The ssh destination of the host's one link: `destination` for an ssh host,
  /// `coder.<workspace>` for a shared hogli host, nil for a perSession host.
  public var sshDestination: String? {
    switch (kind, layout) {
    case (.ssh, _): return destination
    case (.hogli, .shared): return workspace.map { "coder.\($0)" }
    case (.hogli, .perSession): return nil
    }
  }

  private static func kind(of value: JSON) -> HostKind? {
    value["kind"]?.string.flatMap(HostKind.init(rawValue:))
  }

  /// The valid hosts and the invalid ones, by name. Pure.
  public static func parse(_ hosts: [String: JSON]) -> (valid: [String: HostConfig], invalid: [String: InvalidHost]) {
    var valid: [String: HostConfig] = [:]
    var invalid: [String: InvalidHost] = [:]
    // An invalid host has no link, so it does not hold its destination against a later host.
    var owners: [String: String] = [:]
    for name in hosts.keys.sorted() {
      let value = hosts[name] ?? .null
      do {
        let host = try HostConfig(name: name, value: value)
        if let destination = host.sshDestination {
          if let owner = owners[destination] {
            throw APIError("its destination \(destination) is also the destination of \(owner)")
          }
          owners[destination] = name
        }
        valid[name] = host
      } catch {
        invalid[name] = InvalidHost(kind: kind(of: value), problem: "\(error)")
      }
    }
    return (valid, invalid)
  }

  /// The host that the value describes. It throws for the first rule that the value breaks, in
  /// the order of the checks below.
  private init(name: String, value: JSON) throws {
    guard Self.isName(name, first: Self.lowercaseAndDigits, rest: Self.lowercaseAndDigits + "_-"),
      name != SessionHost.local
    else {
      throw APIError("its name may hold only lowercase letters, digits, _ and -, at most 32, and can't be local")
    }
    guard let object = value.object else { throw APIError("its value must be an object") }
    guard let kind = Self.kind(of: value) else { throw APIError("its kind must be hogli or ssh") }

    func read<T>(_ key: String, _ reader: (JSON) -> T?, _ expected: String) throws -> T? {
      guard let value = object[key], value != .null else { return nil }
      guard let read = reader(value) else { throw APIError("its \(key) must be \(expected)") }
      return read
    }
    func string(_ key: String) throws -> String? { try read(key, \.string, "a string") }
    func int(_ key: String) throws -> Int? { try read(key, \.int, "a whole number") }
    func bool(_ key: String) throws -> Bool? { try read(key, \.bool, "true or false") }

    let layoutText = try string("layout")
    let workspace = try string("workspace")
    let destination = try string("destination")
    let region = try string("region")
    let worktreeRoot = try string("worktreeRoot")
    let account = try string("account")
    let claude = try string("claude")
    let tmux = try string("tmux")
    let shell = try string("shell")
    let liveCap = try int("liveCap")
    let linkIdleSeconds = try int("linkIdleSeconds")
    let autoStart = try bool("autoStart")
    var repos: [String: String] = [:]
    if let value = object["repos"], value != .null {
      guard let entries = value.object else { throw APIError("its repos must be an object") }
      for (repo, checkout) in entries {
        guard let path = checkout.string else { throw APIError("its repos value for \(repo) must be a string") }
        repos[repo] = path
      }
    }

    var layout = HostLayout.shared
    if let layoutText {
      guard let named = HostLayout(rawValue: layoutText) else {
        throw APIError("its layout must be shared or perSession")
      }
      layout = named
    }

    switch (kind, layout) {
    case (.ssh, _):
      guard let destination, !destination.isEmpty else { throw APIError("an ssh host needs a destination") }
      let unsafe = destination.unicodeScalars.contains {
        $0.properties.isWhitespace || $0.properties.generalCategory == .control
      }
      if destination.hasPrefix("-") || unsafe {
        throw APIError("its destination can't start with - or hold whitespace or a control character")
      }
      if layout == .perSession { throw APIError("an ssh host can't have the perSession layout") }
      if workspace != nil { throw APIError("an ssh host can't have a workspace") }
      if region != nil { throw APIError("an ssh host can't have a region") }
    case (.hogli, .shared):
      guard let workspace else { throw APIError("a hogli host with the shared layout needs a workspace") }
      guard Self.isName(workspace, first: Self.lettersAndDigits, rest: Self.lettersAndDigits + "-") else {
        throw APIError("its workspace may hold only letters, digits, and -, at most 32, and can't start with -")
      }
      if destination != nil { throw APIError("a hogli host can't have a destination") }
      if region != nil { throw APIError("only a hogli host with the perSession layout can have a region") }
    case (.hogli, .perSession):
      if workspace != nil { throw APIError("a hogli host with the perSession layout can't have a workspace") }
      if worktreeRoot != nil { throw APIError("a hogli host with the perSession layout can't have a worktreeRoot") }
      if destination != nil { throw APIError("a hogli host can't have a destination") }
      if let region, !Self.regions.contains(region) {
        throw APIError("its region must be \(Self.regions.joined(separator: " or "))")
      }
    }

    for repo in repos.keys.sorted() {
      let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
      guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }) else {
        throw APIError("its repos key \(repo) is not owner/name")
      }
      if repos[repo]?.isEmpty == true { throw APIError("its repos value for \(repo) is empty") }
    }
    if let liveCap, liveCap < 1 { throw APIError("its liveCap must be at least 1") }
    if let linkIdleSeconds, linkIdleSeconds < 1 { throw APIError("its linkIdleSeconds must be at least 1") }
    if account?.isEmpty == true { throw APIError("its account can't be empty") }
    for (key, value) in [("claude", claude), ("tmux", tmux), ("shell", shell)] where value?.isEmpty == true {
      throw APIError("its \(key) can't be empty")
    }

    self.name = name
    self.kind = kind
    self.layout = layout
    self.workspace = workspace
    self.destination = destination
    self.region = region
    self.repos = repos
    self.worktreeRoot = worktreeRoot ?? "~/worktrees"
    self.liveCap = liveCap
    self.account = account
    self.autoStart = autoStart ?? true
    self.linkIdleSeconds = linkIdleSeconds ?? 1800
    self.claude = claude
    self.tmux = tmux
    self.shell = shell
  }

  private static let lowercaseAndDigits = "abcdefghijklmnopqrstuvwxyz0123456789"
  private static let lettersAndDigits = lowercaseAndDigits + "ABCDEFGHIJKLMNOPQRSTUVWXYZ"

  /// Whether the text is 1 to 32 characters, the first from `first` and each from `rest`. It
  /// compares Unicode scalars, so a letter with a combining mark never passes as the letter.
  private static func isName(_ text: String, first: String, rest: String) -> Bool {
    let scalars = Array(text.unicodeScalars)
    guard let head = scalars.first, scalars.count <= 32 else { return false }
    return first.unicodeScalars.contains(head) && scalars.allSatisfy(rest.unicodeScalars.contains)
  }
}

public enum LinkState: String, Codable, Sendable { case disconnected, connecting, connected, unreachable }

/// One row of `sb host ls`. A host with no link has no `link`, `since`, or `failures`, and only
/// an invalid host has a `problem`. Only a shared hogli host has a `box`, and only a perSession host has `boxes`.
public struct HostStatus: Codable, Equatable, Sendable {
  public var name: String
  public var kind: String?
  public var destination: String?
  public var link: LinkState?
  public var since: Int64?
  public var failures: Int?
  public var retryAt: Int64?
  public var error: String?
  public var problem: String?
  /// A shared hogli host's devbox: Coder's `latest_build.status`, `absent` when `coder list` lists no such
  /// workspace, or `unread` when `coder list` failed, with its error in `error`. It is nil before sbd's first read.
  public var box: String?
  /// When sbd began the read of `coder list` that `box` comes from, once that read is 30 s old or older. It is nil
  /// for a newer read.
  public var boxReadAt: Int64?
  /// A perSession host's sessions that have a box record.
  public var boxes: Int?
  /// A valid host's `layout`: `shared` or `perSession`.
  public var layout: String?
  /// A valid host's `repos`: each owner/name and its checkout's folder on the host. It is nil when the host names none.
  public var repos: [String: String]?

  public init(
    name: String, kind: String? = nil, destination: String? = nil, link: LinkState? = nil, since: Int64? = nil,
    failures: Int? = nil, retryAt: Int64? = nil, error: String? = nil, problem: String? = nil, box: String? = nil,
    boxReadAt: Int64? = nil, boxes: Int? = nil, layout: String? = nil, repos: [String: String]? = nil
  ) {
    self.name = name
    self.kind = kind
    self.destination = destination
    self.link = link
    self.since = since
    self.failures = failures
    self.retryAt = retryAt
    self.error = error
    self.problem = problem
    self.box = box
    self.boxReadAt = boxReadAt
    self.boxes = boxes
    self.layout = layout
    self.repos = repos
  }
}

/// One check of `sb host setup` and `sb host doctor`: its name, its result, and what it found.
public struct HostCheck: Codable, Equatable, Sendable {
  public enum Result: String, Codable, Sendable { case ok, fail, skip }

  public var check: String
  public var result: Result
  public var detail: String

  /// The checks whose `fail` is a warning, so it leaves the command's exit status at 0.
  public static let warnings: Set<String> = ["signing-key"]
  /// How long `sb host doctor` waits for sbd's answer. Doctor runs `coder whoami`, `coder list`, the check of the
  /// host, and `claude --version`.
  public static let doctorSeconds =
    2 * HostTimeouts.coderSeconds + 2 * HostTimeouts.checkSeconds + HostTimeouts.slackSeconds

  /// How long `sb host setup` waits for sbd's answer. Setup runs doctor's steps, and before them a `coder list`, the
  /// box's start and the wait for its link, the search for tmux, the ssh session for its install and the install, and
  /// the two scripts and the socket forward of the automatic setup.
  public static func setupSeconds(hostWaitSeconds: Double) -> Double {
    let t = HostTimeouts.self
    return doctorSeconds + t.coderSeconds + t.boxStartSeconds + hostWaitSeconds + t.checkSeconds
      + t.tmuxInstallSeconds + 2 * t.setupScriptSeconds + 2 * t.sshHelperSeconds
  }

  public init(_ check: String, _ result: Result, _ detail: String) {
    self.check = check
    self.result = result
    self.detail = oneLine(stripTerminalCodes(detail), max: 500)
  }

  /// Whether the check makes the command exit 1.
  public var fails: Bool { result == .fail && !Self.warnings.contains(check) }
}

/// The limits of the commands that sbd runs for a remote host. `HostCheck` adds them up, so `sb host setup` and
/// `sb host doctor` wait as long as sbd can take.
public enum HostTimeouts {
  /// `coder list`, `coder whoami`, and `coder users show me`.
  public static let coderSeconds = 30.0
  /// hogli waits up to 960 s for a started box's agent.
  public static let boxStartSeconds = 1200.0
  /// Each of the two scripts of the automatic setup on the host.
  public static let setupScriptSeconds = 20.0
  /// `ssh -G`, `ssh -O check`, the `ssh -O forward` of the automatic setup, and the handshake of an ssh
  /// session beside the shared shell.
  public static let sshHelperSeconds = 30.0
  /// Each check that setup and doctor run over the link.
  public static let checkSeconds = 30.0
  public static let tmuxInstallSeconds = 300.0
  /// The time between the commands, and the time that the link waits past a command's timeout.
  public static let slackSeconds = 60.0
}

/// How long to wait before the next try after `failuresInARow` failures. The first failure
/// retries at once. Each further one doubles the wait from 1 s up to 60 s.
public func retryDelayMs(failuresInARow: Int) -> Int64 {
  failuresInARow <= 1 ? 0 : min(60_000, 1000 << min(failuresInARow - 2, 6))
}
