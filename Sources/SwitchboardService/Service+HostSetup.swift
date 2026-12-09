import Foundation
import SwitchboardCore

/// `sb host setup` and `sb host doctor`. Each returns one `HostCheck` per check, in a fixed order. A hogli host
/// gets the checks on this Mac: hogli, coder, and the Coder login. A shared hogli host then gets its box's state, and
/// a shared hogli host or an ssh host gets the checks over its link. Doctor never opens a link and never starts a
/// box. It runs its checks through the link's own machine, so it never runs the automatic setup either. Setup starts
/// a stopped box whatever `autoStart` says, opens the link, installs tmux when it is missing, runs the automatic
/// setup, and then runs the doctor's checks. Both run off the state queue.
extension Service {
  /// The checks of `host-setup` or `host-doctor`, as `[HostCheck]`.
  func hostChecks(_ op: String, _ args: JSON) throws -> JSON {
    guard let name = args["host"]?.string else { throw APIError("\(op) needs a host") }
    let host = try hostConfig(name)
    var checks = host.kind == .hogli ? macChecks() : []
    guard host.layout == .shared else { return try JSON(encoding: checks) }
    let site = try queue.sync { try hostSite(name) }
    return try withSiteUse(site) {
      let run = op == "host-setup" ? setUp(site) : nil
      if host.kind == .hogli { checks.append(boxCheck(site)) }
      checks += linkChecks(site, run)
      return try JSON(encoding: checks)
    }
  }

  // MARK: The checks on this Mac

  private func macChecks() -> [HostCheck] {
    func tool(_ name: String, _ command: String) -> HostCheck {
      guard let path = findExecutable(command) else {
        return HostCheck(name, .fail, "\(command) not found. Set \(name) in \(home.config) to its path")
      }
      return HostCheck(name, .ok, path)
    }
    let login: HostCheck
    do {
      login = HostCheck("coder-login", .ok, try boxTools.whoami())
    } catch {
      login = HostCheck("coder-login", .fail, "\(clause(error)). Check Tailscale and `hogli devbox:setup`")
    }
    var hogli = tool("hogli", config.hogli)
    if let path = findExecutable(config.hogli) {
      do {
        _ = try BoxTools.manifestFolder(of: path, environment: ProcessInfo.processInfo.environment)
      } catch {
        hogli = HostCheck("hogli", .fail, clause(error))
      }
    }
    return [hogli, tool("coder", config.coder), login]
  }

  /// The box's state from a fresh `coder list`. A box that is stopped or starting is fine, because sbd starts it
  /// when a session needs it.
  private func boxCheck(_ site: RemoteSite) -> HostCheck {
    let name = site.config.name
    let workspace = site.config.workspace ?? name
    let read = readCoderList()
    if let error = read.error { return HostCheck("box", .fail, error) }
    guard let status = read.workspace(workspace)?.status else {
      return HostCheck("box", .fail, "coder list has no \(workspace)")
    }
    switch status {
    case "running":
      return HostCheck("box", .ok, "\(workspace) is running")
    case "stopped":
      let starts =
        site.config.autoStart
        ? "sbd starts it when a session needs it"
        : "autoStart is off, so only `sb host connect \(name)` or `sb host setup \(name)` starts it"
      return HostCheck("box", .ok, "\(workspace) is stopped, and \(starts)")
    case "failed", "deleting", "deleted":
      return HostCheck("box", .fail, "\(workspace) is \(status)")
    default:
      return HostCheck("box", .ok, "\(workspace) is \(status)")
    }
  }

  // MARK: Setup

  /// What went wrong in each step of setup.
  private struct SetupRun {
    /// Why the link did not connect.
    var link: String?
    /// Why the install of tmux failed.
    var tmux: String?
    /// Why the automatic setup failed.
    var setup: String?
  }

  private func setUp(_ site: RemoteSite) -> SetupRun {
    var run = SetupRun()
    do {
      try connectForUser(site)
      try awaitLink(site)
    } catch {
      run.link = clause(error)
      return run
    }
    do {
      if try !hasTmux(site) { try installTmux(site) }
    } catch {
      run.tmux = clause(error)
    }
    do {
      try site.prepare(again: true)
    } catch {
      run.setup = clause(error)
    }
    return run
  }

  /// Waits for the link that setup asked for. On a hogli site it waits while hogli starts the box, up to hogli's own
  /// limit, and throws once the start failed. Otherwise it waits `hostWaitSeconds` after the last attempt began.
  private func awaitLink(_ site: RemoteSite) throws {
    let limit = Date().addingTimeInterval(HostTimeouts.boxStartSeconds + config.hostWaitSeconds)
    var deadline = Date().addingTimeInterval(config.hostWaitSeconds)
    while true {
      let status = site.link.status
      if status.state == .connected { return }
      var waits = status.state == .connecting
      if site.config.kind == .hogli {
        let start = queue.sync { siteStates[site.key]?.boxStart } ?? BoxStart()
        if !start.running, let error = start.error {
          throw APIError("\(site.config.workspace ?? site.config.name) didn't start: \(error)")
        }
        waits = waits || start.running || start.asked != nil
      }
      if waits { deadline = Date().addingTimeInterval(config.hostWaitSeconds) }
      if Date() >= deadline || Date() >= limit {
        let why = status.lastFailure.map { ": \($0)" } ?? ""
        throw APIError("\(site.config.name) is not connected (\(status.state.rawValue)\(why))")
      }
      Thread.sleep(forTimeInterval: 0.05)
    }
  }

  private func hasTmux(_ site: RemoteSite) throws -> Bool {
    let r = try site.link.machine.run(
      "/bin/sh", ["-c", RemoteSite.findTool + #"find_tool "${1:-tmux}""#, "sb", site.config.tmux ?? ""], env: nil,
      input: nil, timeout: HostTimeouts.checkSeconds)
    guard r.status == 0 else { throw APIError("the search for tmux failed: \(r.problem)") }
    return !r.stdout.isEmpty
  }

  /// Runs `sudo -n apt-get install -y tmux` in a login shell on the host, so the shell's PATH finds sudo and apt.
  private func installTmux(_ site: RemoteSite) throws {
    let r = try site.link.machine.run(
      "/bin/sh", ["-c", #"exec "${1:-$SHELL}" -l -c "$2""#, "sb", site.config.shell ?? "", Self.tmuxInstall],
      env: nil, input: nil, timeout: HostTimeouts.tmuxInstallSeconds)
    guard r.status == 0 else { throw APIError("`\(Self.tmuxInstall)` failed: \(oneLine(r.problem, max: 200))") }
  }

  private static let tmuxInstall = "sudo -n apt-get install -y tmux"

  // MARK: The checks over the link

  private static let linkCheckNames = ["tmux", "git", "python3", "claude", "token", "shim", "signing-key"]

  /// The checks over the link. While the link is not connected, doctor skips them, and setup fails the first with
  /// the reason.
  private func linkChecks(_ site: RemoteSite, _ run: SetupRun?) -> [HostCheck] {
    let name = site.config.name
    let state = site.link.status.state
    guard state == .connected else {
      let why =
        run?.link.map { "the link did not connect: \($0)" }
        ?? "the link is \(state.rawValue). Run `sb host setup \(name)` to connect it and check the host"
      return unchecked(first: HostCheck("tmux", run == nil ? .skip : .fail, why))
    }
    let facts = site.facts
    let probe: HostProbe
    do {
      probe = try HostProbe(site, facts: facts)
    } catch {
      return unchecked(first: HostCheck("tmux", .fail, "the check of the host got no answer: \(clause(error))"))
    }
    let setUp = "Run `sb host setup \(name)`"
    var checks: [HostCheck] = []
    if let tmux = probe.tmux {
      checks.append(HostCheck("tmux", .ok, "\(tmux) \(probe.tmuxVersion)"))
    } else {
      let missing = "no \(site.config.tmux ?? "tmux") on the host"
      let detail =
        run?.tmux.map { "\(missing), and \($0)" } ?? "\(missing). \(setUp) to install it with `\(Self.tmuxInstall)`"
      checks.append(HostCheck("tmux", .fail, detail))
    }
    checks.append(probe.git.map { HostCheck("git", .ok, $0) } ?? HostCheck("git", .fail, "no git on the host"))
    checks.append(
      probe.python.map { HostCheck("python3", .ok, $0) } ?? HostCheck("python3", .fail, "no python3 on the host"))
    checks.append(claudeCheck(site, shell: facts?.shell ?? site.config.shell ?? ""))
    checks.append(
      probe.token
        ? HostCheck("token", .ok, "the link's connection sets CLAUDE_CODE_OAUTH_TOKEN")
        : HostCheck(
          "token", .fail,
          "the link's connection does not set CLAUDE_CODE_OAUTH_TOKEN, so claude on the host has no login"))
    switch probe.shim {
    case .current:
      checks.append(HostCheck("shim", .ok, "the shim, the hook settings, and the sb wrapper match this sbd's"))
    case .differs:
      checks.append(
        HostCheck(
          "shim", .fail,
          "the shim, the hook settings, or the sb wrapper differ from this sbd's, or the shim or the wrapper is not "
            + "executable. \(setUp)"))
    case .unknown:
      let why = run?.setup ?? site.setupError
      checks.append(
        HostCheck("shim", .fail, "setup has not run on this connection\(why.map { ": \($0)" } ?? ""). \(setUp)"))
    }
    checks.append(probe.signingKeyCheck)
    return checks
  }

  /// The link's checks with `first` in place of the first, and every other one skipped.
  private func unchecked(first: HostCheck) -> [HostCheck] {
    [first] + Self.linkCheckNames.dropFirst().map { HostCheck($0, .skip, "the link's checks did not run") }
  }

  /// `claude --version` in the host's shell, run as the Claude pane runs claude, with a login and an interactive
  /// shell. The shell prints a token first, so the output of a login or rc file is not read as the version.
  private func claudeCheck(_ site: RemoteSite, shell: String) -> HostCheck {
    let token = OutputToken("sb-doctor")
    let claude = shellQuote(claudeCommand(onHost: site.config.name))
    do {
      let r = try site.link.machine.run(
        "/bin/sh",
        ["-c", #"s=${1:-$SHELL}; shift; exec "$s" "$@""#, "sb", shell] + Service.claudeShellFlags
          + [token.command("\(claude) --version")],
        env: nil, input: nil, timeout: HostTimeouts.checkSeconds)
      guard r.status == 0, let version = token.output(r.stdout) else {
        return HostCheck(
          "claude", .fail, "`\(claude) --version` in a login shell failed: \(oneLine(r.problem, max: 200))")
      }
      return HostCheck("claude", .ok, oneLine(version, max: 200))
    } catch {
      return HostCheck("claude", .fail, "`\(claude) --version` got no answer: \(clause(error))")
    }
  }

  /// The error on one line, without a final period, so a sentence can follow it.
  private func clause(_ error: any Error) -> String {
    let line = oneLine("\(error)", max: 300)
    return line.hasSuffix(".") ? String(line.dropLast()) : line
  }
}

/// What one run of `script` on the host found. It runs through the link's own machine, so it never runs the
/// automatic setup, and it writes nothing.
private struct HostProbe {
  enum Shim { case current, differs, unknown }

  var tmux: String?
  var tmuxVersion: String
  var git: String?
  var python: String?
  /// The connection sets CLAUDE_CODE_OAUTH_TOKEN to a value that is not empty. The value never leaves the host.
  var token: Bool
  /// Whether the shim, the settings, and the wrapper match this sbd's, and the shim and the wrapper are executable.
  /// `unknown` when setup has not run on this connection, so sbd can't say what they should hold.
  var shim: Shim
  var signingKeyCheck: HostCheck

  /// Prints, with a NUL after each: the paths of tmux, its version, the paths of git and python3, `set` when the
  /// connection sets the token, `current` or `differs` for the shim, git's `gpg.format` and `user.signingkey`,
  /// the public key that the signing key names, and the status and output of `ssh-add -L`. `$1` is the host's
  /// `tmux` key or empty, `$2` the box's folder or empty before setup, and `$3` to `$5` the shim, the settings,
  /// and the wrapper. It reads only a `.pub` file, so a private key never leaves the host.
  private static let script =
    "set -f\n" + RemoteSite.findTool + #"""
      t=$(find_tool "${1:-tmux}")
      v=
      if [ -n "$t" ]; then v=$("$t" -V 2>&1); fi
      g=$(find_tool git)
      printf '%s\0' "$t" "$v" "$g" "$(find_tool python3)"
      if [ -n "$CLAUDE_CODE_OAUTH_TOKEN" ]; then printf 'set\0'; else printf '\0'; fi
      same() { [ -f "$1" ] && [ ! -L "$1" ] && [ "$(cat "$1"; printf x)" = "${2}x" ]; }
      s=
      if [ -n "$2" ]; then
        s=differs
        if same "$2/bin/sb-shim" "$3" && same "$2/claude-settings.json" "$4" && same "$2/bin/sb" "$5" \
          && [ -x "$2/bin/sb-shim" ] && [ -x "$2/bin/sb" ]; then
        s=current
      fi
      fi
      printf '%s\0' "$s"
      f=
      k=
      if [ -n "$g" ]; then
        f=$("$g" config --get gpg.format)
        k=$("$g" config --get user.signingkey)
      fi
      p=
      case $k in
      '') ;;
      key::*) p=${k#key::} ;;
      ssh-* | ecdsa-* | sk-*) p=$k ;;
      *)
        case $k in '~/'*) k=$HOME/${k#??} ;; esac
        case $k in *.pub) ;; *) k=$k.pub ;; esac
        if [ -f "$k" ]; then p=$(head -n 1 "$k"); fi
        ;;
      esac
      printf '%s\0' "$f" "$k" "$p"
      a=$(ssh-add -L 2>&1)
      printf '%s\0%s\0' "$?" "$a"
      """#

  init(_ site: RemoteSite, facts: BoxFacts?) throws {
    let files = facts.map { [$0.folder, BoxShim.source, BoxShim.settings(for: $0), BoxShim.wrapper(for: $0)] }
    let r = try site.link.machine.run(
      "/bin/sh", ["-c", Self.script, "sb", site.config.tmux ?? ""] + (files ?? ["", "", "", ""]), env: nil, input: nil,
      timeout: HostTimeouts.checkSeconds)
    guard r.status == 0 else { throw APIError("the check of \(site.config.name) failed: \(r.problem)") }
    let f = try RemoteSite.fields(Data(r.stdout.utf8), count: 11, of: "the check of \(site.config.name)")
    func path(_ text: String) -> String? { text.isEmpty ? nil : text }
    tmux = path(f[0])
    tmuxVersion = oneLine(f[1], max: 100)
    git = path(f[2])
    python = path(f[3])
    token = f[4] == "set"
    shim = f[5] == "current" ? .current : f[5] == "differs" ? .differs : .unknown
    signingKeyCheck = Self.signingKey(format: f[6], key: f[7], publicKey: f[8], agentStatus: f[9], agent: f[10])
  }

  /// Whether the host's ssh agent holds the key that git signs with. A failure is a warning, because a session can
  /// work without signed commits.
  static func signingKey(format: String, key: String, publicKey: String, agentStatus: String, agent: String)
    -> HostCheck
  {
    let name = "signing-key"
    guard !key.isEmpty else { return HostCheck(name, .skip, "the host's git sets no user.signingkey") }
    guard format == "ssh" else {
      return HostCheck(name, .skip, "the host's git signs with \(format.isEmpty ? "openpgp" : format), not an ssh key")
    }
    let cantSign = "so git on the host can't sign commits"
    func words(_ line: Substring) -> ArraySlice<Substring> { line.split(separator: " ").prefix(2) }
    let wanted = words(Substring(publicKey))
    guard wanted.count == 2 else {
      return HostCheck(name, .fail, "warning: can't read the public key of user.signingkey \(key), \(cantSign)")
    }
    guard agentStatus == "0" else {
      return HostCheck(name, .fail, "warning: ssh-add -L on the host failed: \(oneLine(agent, max: 200)), \(cantSign)")
    }
    guard agent.split(separator: "\n").contains(where: { words($0) == wanted }) else {
      return HostCheck(name, .fail, "warning: the host's ssh agent does not hold user.signingkey, \(cantSign)")
    }
    return HostCheck(name, .ok, "the host's ssh agent holds user.signingkey")
  }
}
