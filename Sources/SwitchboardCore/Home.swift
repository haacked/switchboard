import Foundation

/// The folder that holds sbd's state, socket, terminals, and settings. It is
/// `path` when given, else $SB_HOME when set and not empty, else ~/.sb. A test
/// runs a private sbd by setting SB_HOME.
public struct Home: Sendable {
  public let path: String

  public init(path: String? = nil) {
    let env = ProcessInfo.processInfo.environment["SB_HOME"]
    self.path = (path ?? env.flatMap { $0.isEmpty ? nil : $0 } ?? "~/.sb").expandingTilde
  }

  public var socket: String { "\(path)/sbd.sock" }
  /// Where the ssh links to remote hosts keep their control sockets.
  public var sshFolder: String { "\(path)/ssh" }
  /// The file that the running sbd holds an exclusive lock on.
  public var lock: String { "\(path)/sbd.lock" }
  public var database: String { "\(path)/sb.db" }
  public var tmuxSocket: String { "\(path)/tmux.sock" }
  public var tmuxConfig: String { "\(path)/tmux.conf" }
  public var config: String { "\(path)/config.json" }
  /// The user's review prompt templates, each of which replaces the shipped template of the same name.
  public var prompts: String { "\(path)/prompts" }
  /// The folder of the account that `sb account use` chose, or no file.
  public var activeAccount: String { "\(path)/account" }
  public var log: String { "\(path)/sbd.log" }
  /// The summaries that sbd saved beside the findings of its audit.
  public var audit: String { "\(path)/audit" }
  /// Where the app saves the message fields' unsent text and images.
  public var drafts: String { "\(path)/drafts" }
  /// Where a terminal receives the files that a drag promises, one folder per drop. Nothing deletes them, because a
  /// promise can move its file there, as the screenshot thumbnail does.
  public var drops: String { "\(path)/drops" }
  /// Holds `on` while `sb autocontinue on` is in force.
  public var autoContinue: String { "\(path)/auto-continue" }
  /// A folder for each installed extension, with its manifest and the cache of its items.
  public var extensions: String { "\(path)/extensions" }
  /// sbd's cache of open issues from the configured sources.
  public var issues: String { "\(path)/issues.json" }
  /// The labels that the skill classifier gave the skills a Manager can load, by cache key.
  public var skillLabels: String { "\(path)/skill-labels.json" }
  /// Holds `on` while `sb activity on` is in force.
  public var activityLog: String { "\(path)/activity-log" }
  /// The secret that sbd hashes message text with for the activity log.
  public var activityKey: String { "\(path)/activity.key" }
  /// The --mcp-config file that every session gets, which lists the shared MCP servers.
  public var mcpConfig: String { "\(path)/mcp-config.json" }
  /// Where sbd writes each shared MCP server's launcher script.
  public var mcpFolder: String { "\(path)/mcp" }

  /// The folder that the Manager session runs in.
  public var managerFolder: String { "\(path)/manager" }

  /// Holds a folder per group chat.
  public var chatsFolder: String { "\(path)/chats" }
  /// The folder that a group's chat runs in.
  public func chatFolder(_ group: String) -> String { "\(chatsFolder)/\(group)" }

  /// Where sbd writes a session's launcher script.
  public func sessionFolder(_ id: String) -> String { "\(path)/sessions/\(id)" }
  /// The calls on this Mac's machine and site, which sbd writes when config.json sets `machineLog`.
  public var machineLog: String { "\(path)/mac-machine.log" }
  /// Where the removal job moves a worktree's folder before it deletes it in
  /// the background. Each folder is named after its session's id.
  public var trash: String { "\(path)/trash" }
  /// Where sbd sets a Done session's worktree aside before it deletes it. It is not in the trash, because sbd deletes
  /// each trash entry that no removal names.
  public func doneWorktreeFolder(_ id: String) -> String { "\(savedWorktree(id))/worktree" }
  /// Holds everything that sbd keeps of a Done session's worktree. Only the user can open it, because the saved files
  /// can hold secrets.
  public func savedWorktree(_ id: String) -> String { "\(path)/done-worktrees/\(id)" }
  /// Where the worktree's ignored files are while it is gone, by their paths in it.
  public func savedFiles(_ id: String) -> String { "\(savedWorktree(id))/files" }
  /// Where the tools' files from git's folder of the worktree are while the worktree is gone.
  public func savedGitFiles(_ id: String) -> String { "\(savedWorktree(id))/admin" }
  /// Where a running explanation keeps its text copy of a transcript. sbd empties it at start, because a crash can
  /// leave a copy behind.
  public var explain: String { "\(path)/explain" }
  /// Where sbd keeps copies of the images sent to a session. Removing the
  /// session removes its session folder, and these with it.
  public func attachmentsFolder(_ id: String) -> String { "\(sessionFolder(id))/attachments" }
  /// Where sbd keeps a reclaimed session's restore log. Removing the session removes it.
  public func reclaimedFolder(_ id: String) -> String { "\(path)/reclaimed/\(id)" }
  /// The --settings file that the session's claude gets.
  public func claudeSettings(_ id: String) -> String { "\(sessionFolder(id))/claude-settings.json" }

  /// The folder of the sockets that sbd listens on for its remote hosts.
  public var hostsFolder: String { "\(path)/hosts" }
  /// The socket that sbd listens on for the requests of a remote site. An ssh forward connects the site's
  /// `~/.sb/sbd.sock` to it.
  public func hostSocket(_ site: SiteKey) -> String { "\(hostsFolder)/\(site.folder)/sbd.sock" }

  public func create() throws {
    try FileManager.default.createDirectory(
      atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  }

  /// The settings in config.json. A missing file gives the defaults, and a file that doesn't decode throws.
  public func readConfig() throws -> Config {
    guard let data = FileManager.default.contents(atPath: config) else { return Config() }
    return try JSONCoding.decoder.decode(Config.self, from: data)
  }

  public func loadConfig() -> Config {
    do {
      return try readConfig()
    } catch {
      FileHandle.standardError.write(Data("sbd: ignoring \(config): \(error)\n".utf8))
      return Config()
    }
  }
}

/// Settings from $SB_HOME/config.json. Every field is optional there.
public struct Config: Codable, Equatable, Sendable {
  /// The claude command. A test points it at a stub.
  public var claude: String = "claude"
  /// The codex command, which sbd runs for `codex login status`. A test points it at a stub.
  public var codex: String = "codex"
  /// The folder of Codex's system config, which holds `config.toml` and `managed_config.toml`. A test points it at
  /// a folder of its own.
  public var codexSystemFolder: String = "/etc/codex"
  /// How long a session sits idle after its turn ends before sbd stops claude.
  public var idleStopSeconds: Int = 900
  /// The most claude processes that may run at once, or nil for no limit. Further starts queue. A missing key means
  /// 10, and `null` means no limit.
  public var liveCap: Int? = Config.defaultLiveCap
  public static let defaultLiveCap = 10
  /// Orgs and repositories whose sessions get a live slot first, highest
  /// first (`LivePriority`).
  public var livePriority: [String] = []
  /// How often sbd checks its processes and stops idle sessions.
  public var tickSeconds: Double = 1
  /// The model that a new work session stores and starts on, unless its caller names one.
  public var model = "opus"
  /// Where `sb new --branch` creates worktrees: <root>/<repo>/<branch>.
  public var worktreeRoot: String = "~/dev/worktrees"
  /// The tmux binary, or nil to look on PATH, then in Homebrew's and the
  /// system's bin folders.
  public var tmux: String?
  /// The shell for both panes, or nil for the user's login shell.
  public var shell: String?
  /// Extra arguments for every claude command, such as --strict-mcp-config.
  /// A session in auto mode passes its --permission-mode after these, so it
  /// wins over one here.
  public var claudeArgs: [String] = []
  /// Whether new sessions start claude in auto mode. `sb new --no-auto` opts one out.
  public var autoMode = true
  /// Whether new work sessions open their shell pane. `sb open-shell` changes it.
  public var openShell = true
  /// Extra environment for both panes, such as CLAUDE_CONFIG_DIR.
  public var env: [String: String] = [:]
  /// `env` and `claudeArgs` as a session saves them when it starts a conversation.
  public var launchSettings: LaunchSettings { LaunchSettings(env: env, claudeArgs: claudeArgs) }
  /// Lets the `clock` request move sbd's clock forward. While the home holds
  /// `hold-paste`, each paste waits before it starts. A paste that starts
  /// while the home holds `hold-delivered` waits until the file is gone before
  /// sbd records `delivered`. Only tests set it.
  public var testClock = false
  /// Makes sbd append every call on this Mac's machine and site to `Home.machineLog`. Only tests set it.
  public var machineLog = false
  /// How long a request that needs a remote host waits for the host's link. Only tests change it.
  public var hostWaitSeconds: Double = 15
  /// How long a request such as `reply` waits for its read of a session's transcript, and how long a request such as
  /// `send` waits for its session's host to connect and answer. It stays below the 30 s that a `Client` call waits by
  /// default. Only tests change it.
  public var hostReadSeconds: Double = 20
  /// How long after claude's SessionStart sbd waits before it pastes a message. 1.5 s covers the redraws of
  /// claude's prompt that Phase 0 measured. Only tests change it.
  public var pasteSettleSeconds: Double = 1.5
  /// How long a stop waits for claude to exit after SIGTERM. A pane stop then waits as long for the session's
  /// processes. Only tests change it.
  public var stopWaitSeconds: Double = 5
  /// How long sbd waits for a gh call that requests a review or posts or lists a draft reply. Only tests change it.
  public var reviewTimeoutSeconds: Double = 60
  /// How long sbd waits for a git command that only reads, such as the checks before a worktree goes. The GitHub
  /// poll waits at most 30 s. Only tests change it.
  public var gitTimeoutSeconds: Double = 120
  /// The MCP servers that sbd runs once and shares with every session, by
  /// the name that sessions see.
  public var mcpServers: [String: MCPServer] = [:]
  /// The ssh command for links to remote hosts. A test points it at a stub.
  public var ssh = "ssh"
  /// The coder command that reads a hogli host's devbox. The default is the binary that hogli keeps, whose version matches
  /// the Coder server.
  public var coder = "~/.hogli/bin/coder"
  /// The hogli command that starts a hogli host's devbox.
  public var hogli = "hogli"
  /// The valid remote hosts, by name.
  public var hosts: [String: HostConfig] = [:]
  /// The invalid entries of `hosts` in config.json, by name. It is not read from or written to
  /// JSON.
  public var invalidHosts: [String: InvalidHost] = [:]
  /// Local checkouts by `owner/name`, for repositories outside `repoRoots`.
  public var repos: [String: String] = [:]
  /// Folders that hold checkouts at <root>/<owner>/<name>.
  public var repoRoots: [String] = ["~/dev"]
  /// Goes before a branch name that `followup start` makes from a title.
  public var branchPrefix = ""
  /// The file that `followup import` reads when the request names none.
  public var followupsFile = "~/dev/haacked/notes/PostHog/Followups.md"
  /// Names of ignored files and folders that `sb cleanup` may delete besides
  /// build output and a top-level `.notes` folder, such as `.env`.
  public var cleanupDeletes: [String] = []
  /// The supacode command, which deletes a worktree that Supacode locked. A test points it at a stub.
  public var supacode = "supacode"
  /// How long the removal job waits after `rm-queue` before it starts a session, so the app's Undo can bring
  /// the session back with nothing stopped.
  public var removalDelaySeconds = 5
  public static let maxRemovalDelaySeconds = 86_400
  /// How many days a work session stays Done before sbd removes it, or 0 for never. `sb auto-remove` changes it.
  public var removeDoneAfterDays = 0
  public static let maxRemoveDoneAfterDays = 365
  /// Whether sbd removes the worktree of a session that is marked Done. `Service.doneWorktreeSettings` reads it from
  /// the file, because this value is also the default of a config.json that sbd couldn't read.
  public var doneWorktrees = DoneWorktreeSettings()
  /// The context size in tokens at which a Manager conversation's header suggests ending it. 0 turns that hint off.
  public var conversationHintTokens = 120_000
  public static let maxConversationHintTokens = 10_000_000
  /// The longest wait that `hostReadSeconds`, `pasteSettleSeconds`, `stopWaitSeconds`, `reviewTimeoutSeconds`, and
  /// `gitTimeoutSeconds` accept.
  public static let maxWaitSeconds = 86_400.0
  /// Makes the removal job treat the trash as on another volume than every
  /// worktree. sbd reads it only with `testClock`.
  public var testTrashOtherVolume = false
  /// The Claude config folders whose sessions `sb import` lists, or nil for
  /// `ClaudeAccount.discover()`. ~/.claude means Claude's default account.
  public var claudeConfigDirs: [String]?
  /// The Codex homes that sbd lists as Codex accounts, or nil for each
  /// ~/.codex and ~/.codex-* folder. An entry need not be named like ~/.codex-*.
  public var codexHomes: [String]?
  public var github = GitHubSettings()
  public var gitlab = GitLabSettings()
  public var depot = DepotSettings()
  /// How sbd logs in to ArgoCD.
  public var argocd = ArgoCDSettings()
  public var trunk = TrunkSettings()
  /// How many new events a session collects before sbd saves a snapshot of its
  /// state. 0 turns snapshots off, and sbd replays every event at start.
  public var snapshotEvery = 500
  public var triage = TriageSettings()
  public var autoContinue = AutoContinueSettings()
  public var usage = UsageSettings()
  public var docket = DocketSettings()
  /// How sbd reads the Slack threads among the sessions' links.
  public var slack = SlackSettings()
  public var planUpdates = PlanUpdateSettings()
  public var quickAsk = QuickAskSettings()
  public var explain = ExplainSettings()
  public var `operator` = OperatorSettings()
  public var managerSkills = ManagerSkillSettings()
  public var sessionNames = SessionNameSettings()
  public var reclaim = ReclaimSettings()
  public var manager = ManagerSettings()
  /// The Operator chat's model and auto-compact window.
  public var operatorChat = OperatorChatSettings()
  public var recheck = RecheckSettings()
  /// Where the Issues view reads issues from, the team, and the Start presets.
  public var issues = IssueSettings()
  /// The PostHog self-driving inbox reports that the Self-driving view lists.
  public var selfDriving = SelfDrivingSettings()
  /// The sources of work items besides the built-in views.
  public var extensions = ExtensionSettings()
  /// What the user wrote about themselves, which every session's launch prompt ends with.
  public var profile = UserProfile()

  public init() {}

  enum CodingKeys: String, CodingKey {
    case claude, codex, codexSystemFolder, idleStopSeconds, liveCap, livePriority, tickSeconds, model, worktreeRoot,
      tmux, shell,
      claudeArgs,
      autoMode, openShell, env
    case testClock, machineLog, hostWaitSeconds, hostReadSeconds, pasteSettleSeconds, stopWaitSeconds,
      reviewTimeoutSeconds,
      gitTimeoutSeconds, mcpServers,
      ssh, coder, hogli, hosts, repos, repoRoots, branchPrefix, followupsFile,
      cleanupDeletes, supacode, removalDelaySeconds, removeDoneAfterDays, doneWorktrees,
      conversationHintTokens
    case claudeConfigDirs, codexHomes, github, gitlab, depot, argocd, trunk, snapshotEvery, triage, autoContinue, usage,
      docket,
      slack, planUpdates,
      quickAsk, explain, managerSkills, sessionNames, reclaim
    case manager, operatorChat
    case issues, `operator`, selfDriving, extensions, profile
    case recheck = "recheckSeconds"
    case testTrashOtherVolume
  }

  /// A wait in seconds from config.json, or nil when the key is missing or null. sbd turns a wait into whole
  /// milliseconds or nanoseconds, and a value outside `0...maxWaitSeconds` would trap there. Such a value, or one
  /// that is not a number, logs a line and returns nil, because throwing would make sbd ignore all of config.json.
  private static func wait(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) throws -> Double? {
    try bounded(c, key, must: "a number of seconds from 0 to \(Int(maxWaitSeconds))") {
      $0.double.flatMap { (0...maxWaitSeconds).contains($0) ? $0 : nil }
    }
  }

  /// The whole number under `key` when it is from 0 to `max`, or nil. A bad value logs and returns nil, so it keeps
  /// the default. Throwing would make sbd ignore all of config.json.
  private static func decodeBounded(
    _ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys, upTo max: Int, unit: String
  ) throws -> Int? {
    try bounded(c, key, must: "a whole number of \(unit) from 0 to \(max)") {
      $0.int.flatMap { (0...max).contains($0) ? $0 : nil }
    }
  }

  /// The value under `key` that `read` accepts. A missing or null key returns nil. A value that `read` refuses logs
  /// that it must be `must` and returns nil.
  private static func bounded<T>(
    _ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys, must: String, _ read: (JSON) -> T?
  ) throws -> T? {
    guard let value = try c.decodeIfPresent(JSON.self, forKey: key), value != .null else { return nil }
    if let accepted = read(value) { return accepted }
    logLine("skipping \(key.stringValue): its value must be \(must)")
    return nil
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = Config()
    claude = try c.decodeIfPresent(String.self, forKey: .claude) ?? d.claude
    codex = try c.decodeIfPresent(String.self, forKey: .codex) ?? d.codex
    codexSystemFolder = try c.decodeIfPresent(String.self, forKey: .codexSystemFolder) ?? d.codexSystemFolder
    idleStopSeconds = try c.decodeIfPresent(Int.self, forKey: .idleStopSeconds) ?? d.idleStopSeconds
    tickSeconds = try c.decodeIfPresent(Double.self, forKey: .tickSeconds) ?? d.tickSeconds
    liveCap = try c.contains(.liveCap) ? c.decodeIfPresent(Int.self, forKey: .liveCap) : d.liveCap
    // A bad entry is skipped. Throwing would make sbd ignore all of config.json.
    let priority = LivePriority.parse(try c.decodeIfPresent(JSON.self, forKey: .livePriority))
    livePriority = priority.entries
    for problem in priority.problems { logLine("skipping \(problem)") }
    model = SessionModel.configModel(try c.decodeIfPresent(JSON.self, forKey: .model), key: "model") ?? d.model
    worktreeRoot = try c.decodeIfPresent(String.self, forKey: .worktreeRoot) ?? d.worktreeRoot
    tmux = try c.decodeIfPresent(String.self, forKey: .tmux)
    shell = try c.decodeIfPresent(String.self, forKey: .shell)
    claudeArgs = try c.decodeIfPresent([String].self, forKey: .claudeArgs) ?? d.claudeArgs
    autoMode = try c.decodeIfPresent(Bool.self, forKey: .autoMode) ?? d.autoMode
    openShell = try c.decodeIfPresent(Bool.self, forKey: .openShell) ?? d.openShell
    env = try c.decodeIfPresent([String: String].self, forKey: .env) ?? d.env
    testClock = try c.decodeIfPresent(Bool.self, forKey: .testClock) ?? d.testClock
    machineLog = try c.decodeIfPresent(Bool.self, forKey: .machineLog) ?? d.machineLog
    hostWaitSeconds = try c.decodeIfPresent(Double.self, forKey: .hostWaitSeconds) ?? d.hostWaitSeconds
    hostReadSeconds = try Self.wait(c, .hostReadSeconds) ?? d.hostReadSeconds
    pasteSettleSeconds = try Self.wait(c, .pasteSettleSeconds) ?? d.pasteSettleSeconds
    stopWaitSeconds = try Self.wait(c, .stopWaitSeconds) ?? d.stopWaitSeconds
    reviewTimeoutSeconds = try Self.wait(c, .reviewTimeoutSeconds) ?? d.reviewTimeoutSeconds
    gitTimeoutSeconds = try Self.wait(c, .gitTimeoutSeconds) ?? d.gitTimeoutSeconds
    // This skips a server that doesn't decode, such as a stdio one copied from
    // a Claude config. Throwing would make sbd ignore all of config.json.
    for (name, value) in try c.decodeIfPresent([String: JSON].self, forKey: .mcpServers) ?? [:] {
      do {
        mcpServers[name] = try JSONCoding.convert(value, to: MCPServer.self)
      } catch {
        logLine("skipping MCP server \(name): \(error)")
      }
    }
    ssh = try c.decodeIfPresent(String.self, forKey: .ssh) ?? d.ssh
    coder = try c.decodeIfPresent(String.self, forKey: .coder) ?? d.coder
    hogli = try c.decodeIfPresent(String.self, forKey: .hogli) ?? d.hogli
    // An invalid host is left out and listed in `invalidHosts`. Throwing would make sbd ignore
    // all of config.json.
    switch try c.decodeIfPresent(JSON.self, forKey: .hosts) {
    case .object(let entries):
      (hosts, invalidHosts) = HostConfig.parse(entries)
      for (name, host) in invalidHosts.sorted(by: { $0.key < $1.key }) {
        logLine("skipping host \(name): \(host.problem)")
      }
    case nil, .null:
      break
    default:
      logLine("skipping hosts: its value must be an object")
    }
    repos = try c.decodeIfPresent([String: String].self, forKey: .repos) ?? d.repos
    repoRoots = try c.decodeIfPresent([String].self, forKey: .repoRoots) ?? d.repoRoots
    branchPrefix = try c.decodeIfPresent(String.self, forKey: .branchPrefix) ?? d.branchPrefix
    followupsFile = try c.decodeIfPresent(String.self, forKey: .followupsFile) ?? d.followupsFile
    cleanupDeletes = try c.decodeIfPresent([String].self, forKey: .cleanupDeletes) ?? d.cleanupDeletes
    supacode = try c.decodeIfPresent(String.self, forKey: .supacode) ?? d.supacode
    removalDelaySeconds =
      try Self.decodeBounded(c, .removalDelaySeconds, upTo: Self.maxRemovalDelaySeconds, unit: "seconds")
      ?? d.removalDelaySeconds
    removeDoneAfterDays =
      try Self.decodeBounded(c, .removeDoneAfterDays, upTo: Self.maxRemoveDoneAfterDays, unit: "days")
      ?? d.removeDoneAfterDays
    doneWorktrees = try c.decodeIfPresent(DoneWorktreeSettings.self, forKey: .doneWorktrees) ?? d.doneWorktrees
    conversationHintTokens =
      try Self.decodeBounded(c, .conversationHintTokens, upTo: Self.maxConversationHintTokens, unit: "tokens")
      ?? d.conversationHintTokens
    testTrashOtherVolume =
      try c.decodeIfPresent(Bool.self, forKey: .testTrashOtherVolume) ?? d.testTrashOtherVolume
    claudeConfigDirs = try c.decodeIfPresent([String].self, forKey: .claudeConfigDirs)
    codexHomes = try c.decodeIfPresent([String].self, forKey: .codexHomes)
    github = try c.decodeIfPresent(GitHubSettings.self, forKey: .github) ?? d.github
    gitlab = try c.decodeIfPresent(GitLabSettings.self, forKey: .gitlab) ?? d.gitlab
    depot = try c.decodeIfPresent(DepotSettings.self, forKey: .depot) ?? d.depot
    argocd = try c.decodeIfPresent(ArgoCDSettings.self, forKey: .argocd) ?? d.argocd
    trunk = try c.decodeIfPresent(TrunkSettings.self, forKey: .trunk) ?? d.trunk
    snapshotEvery = try c.decodeIfPresent(Int.self, forKey: .snapshotEvery) ?? d.snapshotEvery
    triage = try c.decodeIfPresent(TriageSettings.self, forKey: .triage) ?? d.triage
    autoContinue = try c.decodeIfPresent(AutoContinueSettings.self, forKey: .autoContinue) ?? d.autoContinue
    usage = try c.decodeIfPresent(UsageSettings.self, forKey: .usage) ?? d.usage
    docket = try c.decodeIfPresent(DocketSettings.self, forKey: .docket) ?? d.docket
    slack = try c.decodeIfPresent(SlackSettings.self, forKey: .slack) ?? d.slack
    planUpdates = try c.decodeIfPresent(PlanUpdateSettings.self, forKey: .planUpdates) ?? d.planUpdates
    quickAsk = try c.decodeIfPresent(QuickAskSettings.self, forKey: .quickAsk) ?? d.quickAsk
    explain = try c.decodeIfPresent(ExplainSettings.self, forKey: .explain) ?? d.explain
    managerSkills = try c.decodeIfPresent(ManagerSkillSettings.self, forKey: .managerSkills) ?? d.managerSkills
    sessionNames = try c.decodeIfPresent(SessionNameSettings.self, forKey: .sessionNames) ?? d.sessionNames
    reclaim = try c.decodeIfPresent(ReclaimSettings.self, forKey: .reclaim) ?? d.reclaim
    manager = try c.decodeIfPresent(ManagerSettings.self, forKey: .manager) ?? d.manager
    do {
      operatorChat = try c.decodeIfPresent(OperatorChatSettings.self, forKey: .operatorChat) ?? d.operatorChat
    } catch {
      logLine("skipping operatorChat: \(error)")
    }
    recheck = try c.decodeIfPresent(RecheckSettings.self, forKey: .recheck) ?? d.recheck
    `operator` = try c.decodeIfPresent(OperatorSettings.self, forKey: .operator) ?? d.operator
    // sbd logs a bad `issues` section and keeps the defaults. Throwing would make sbd ignore all of config.json.
    do {
      issues = try c.decodeIfPresent(IssueSettings.self, forKey: .issues) ?? d.issues
    } catch {
      logLine("skipping issues: \(error)")
    }
    // A bad field resets the whole section to its defaults, as for `issues`.
    do {
      selfDriving = try c.decodeIfPresent(SelfDrivingSettings.self, forKey: .selfDriving) ?? d.selfDriving
    } catch {
      logLine("skipping selfDriving: \(error)")
    }
    do {
      extensions = try c.decodeIfPresent(ExtensionSettings.self, forKey: .extensions) ?? d.extensions
    } catch {
      logLine("skipping extensions: \(error)")
    }
    do {
      profile = try c.decodeIfPresent(UserProfile.self, forKey: .profile) ?? d.profile
    } catch {
      logLine("skipping profile: \(error)")
    }
  }
}

extension String {
  public var expandingTilde: String { (self as NSString).expandingTildeInPath }

  /// The repository as sbd should get it. sbd runs in another folder, so a
  /// path becomes absolute. An `owner/name` or a bare name stays as it is.
  public var repositoryArgument: String {
    ["/", "~", "."].contains(where: hasPrefix) ? URL(fileURLWithPath: expandingTilde).standardizedFileURL.path : self
  }
}

public func isDirectory(_ path: String) -> Bool {
  var isDir: ObjCBool = false
  return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
}

/// The path with every symlink resolved, or nil when the path doesn't exist.
public func realPath(_ path: String) -> String? {
  guard let resolved = realpath(path, nil) else { return nil }
  defer { free(resolved) }
  return String(cString: resolved)
}
