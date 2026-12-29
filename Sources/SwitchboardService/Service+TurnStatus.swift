import Foundation
import SwitchboardCore

/// Claude Code sends no hook when Escape interrupts a turn, so sbd would keep
/// the turn running. Once a turn has had no event for 10 s, the tick asks
/// `claude agents --json` about it. A row that says `idle` ends the turn. A
/// long tool call reads `busy` and keeps its turn. Each session backs off
/// between checks (see `TurnProbe`). One `claude agents` run per account
/// answers every session that is due in that account. For the sessions on a
/// host, one run on the host answers every session that is due there.
extension Service {
  /// The tick waits for `claude agents`, so a claude that hangs gets SIGTERM
  /// after this many seconds.
  static let turnCheckTimeout = 15.0

  struct TurnCheck {
    var id: String
    var claudeSessionId: String
    var activity: Int64
  }

  /// The checks that one `claude agents` run answers: those of one account at one site.
  private struct TurnChecks {
    var site: any SessionSite
    var account: SessionAccount
    var checks: [TurnCheck]
  }

  /// Ends the turns of the sessions that `claude agents` reports idle. It
  /// runs claude off the state queue.
  func endIdleTurns() {
    let all = queue.sync { dueTurnChecks(now: nowMs()) }
    guard !all.isEmpty else { return }
    let claude = findExecutable(config.claude)
    // Without this Mac's claude, only the sessions on a host can be checked.
    let due = all.filter { claude != nil || $0.site is RemoteSite }
    guard !due.isEmpty else { return }
    let answers = work.mapAtOnce(due) { group in
      (
        group.account, group.checks,
        Result { () throws -> [ClaudeSession] in
          if let host = group.site as? RemoteSite {
            return try agentRows(at: host, seen: nowMs(), timeout: Service.turnCheckTimeout)
          }
          guard let claude else { throw APIError("can't find \(config.claude)") }
          guard case .local(let account) = group.account else {
            throw APIError("\(group.account.key) is no account of this Mac")
          }
          return try agentRows(
            claude, account: account, seen: nowMs(), timeout: Service.turnCheckTimeout, on: group.site.machine)
        }
      )
    }
    queue.sync {
      for (account, checks, list) in answers {
        switch list {
        case .failure(let error):
          logLine("can't check the turns in \(account.key): \(error)")
        case .success(let rows):
          let idle = Service.idleTurns(rows)
          for check in checks where idle.contains(check.claudeSessionId) {
            endTurn(check, account: account.key)
          }
        }
      }
    }
  }

  /// The sessions whose turn has gone quiet, by site and account.
  private func dueTurnChecks(now: Int64) -> [TurnChecks] {
    var due: [TurnChecks] = []
    for id in entries.keys.sorted() {
      guard let e = entries[id], e.facts.live, e.facts.turnRunning, supports(.idleProbe, e.session),
        case .running = claudeState(id)
      else { continue }
      let activity = e.facts.lastActivity
      guard entries[id]?.turnProbe.check(activity: activity, now: now) == true else { continue }
      let site = self.site(for: e.session)
      let account = claudeAccount(of: id)
      // `claude agents` must not run under a folder that became a Codex account while its claude ran.
      if case .codex = account { continue }
      let check = TurnCheck(id: id, claudeSessionId: e.session.claudeSessionId, activity: activity)
      if let i = due.firstIndex(where: { $0.site === site && $0.account == account }) {
        due[i].checks.append(check)
      } else {
        due.append(TurnChecks(site: site, account: account, checks: [check]))
      }
    }
    return due
  }

  /// The Claude account that the session's claude runs under. SessionStart
  /// names the transcript, <account>/projects/<folder>/<id>.jsonl, in the
  /// account that claude uses, which a shell profile or a wrapper can pick.
  /// Before a SessionStart, the account is the one that the pane sets.
  /// A session on a host runs under that host's login, which is no account of this Mac. Its answer names the
  /// host and is no folder. A folder that `codexName` names is `.codex`, and so is the account of a Codex session,
  /// whose stored account is its CODEX_HOME.
  func claudeAccount(of id: String) -> SessionAccount {
    if let host = entries[id]?.session.host { return .host(host) }
    if let session = entries[id]?.session, session.agent == .codex {
      return .codex(CodexAccount(folder: session.claudeConfigDir ?? ""))
    }
    return SessionAccount(account(folder: localAccountFolder(of: id)))
  }

  /// The folder of the session's transcript account, else the one that its pane sets.
  private func localAccountFolder(of id: String) -> String {
    if let e = entries[id], let path = e.facts.transcriptPath,
      ClaudeTranscript.isFile(path, of: e.session.claudeSessionId)
    {
      let projects = ((path as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent as NSString
      if projects.lastPathComponent == "projects" { return projects.deletingLastPathComponent }
    }
    return paneAccountFolder(id)
  }

  /// The conversations that `claude agents` lists with a running claude that sits idle.
  static func idleTurns(_ rows: [ClaudeSession]) -> Set<String> {
    Set(rows.filter { $0.running && $0.status == "idle" }.map(\.id))
  }

  /// Ends the turn unless an event arrived while claude ran.
  func endTurn(_ check: TurnCheck, account: String) {
    guard let e = entries[check.id], e.facts.turnRunning, e.facts.lastActivity == check.activity,
      e.session.claudeSessionId == check.claudeSessionId
    else { return }
    record(check.id, "idle", ["account": .string(account)])
    deliverPending(check.id, after: 0.5)
  }
}

/// The account that a session's claude runs under. A session on a host runs
/// under that host's login, which is no account of this Mac.
enum SessionAccount: Hashable {
  case local(ClaudeAccount)
  /// A Codex session's account, or a folder that became a Codex account. No Claude-only consumer may use it.
  case codex(CodexAccount)
  case host(String)

  /// The local account's folder, or "<host>:~/.claude" for a host. The host
  /// form names the host and is no folder. Events, logs, and quota lookups use
  /// the key.
  var key: String {
    switch self {
    case .local(let account): account.folder
    case .codex(let account): account.folder
    case .host(let host): Account.key(ofHost: host)
    }
  }

  /// The account of a session on this Mac, or nil for a host.
  var account: Account? {
    switch self {
    case .local(let account): .claude(account)
    case .codex(let account): .codex(account)
    case .host: nil
    }
  }

  init(_ account: Account) {
    switch account {
    case .claude(let account): self = .local(account)
    case .codex(let account): self = .codex(account)
    }
  }
}
