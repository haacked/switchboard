import Foundation
import SwitchboardCore

extension Service {
  /// The repositories that the host's `repos` give `folder`, an absolute path on the host.
  func repositories(at folder: String, on site: RemoteSite) throws -> [String] {
    SessionHost.repositories(at: folder, in: site.config.repos, home: try site.expand("~"))
  }

  /// What a new session saves for `folder`, or nil when the host's `repos` don't name it. `folder` is as typed: absolute,
  /// below `~`, or relative to the host's home. Pass the folder that `repos` or the user named and not the one that git
  /// printed, because git prints a checkout's real path, which `repos` don't name when they name a symlink or a
  /// subfolder.
  func startRepositories(at folder: String, on site: RemoteSite) throws -> Box<StartRepositories>? {
    let folder = try site.expand(SessionHost.hostFolder(folder, cwd: try site.userHome()))
    let names = try repositories(at: folder, on: site)
    return names.isEmpty ? nil : Box(StartRepositories(folder: folder, names: names))
  }

  /// Throws before the first launch of a session on a shared host when config.json changed which repositories it gives
  /// the session's folder, and the folder lacks a github.com remote for one that it gave the folder when sbd saved the
  /// session. While config.json gives the folder to the same repositories, it runs no command, so a checkout without
  /// such a remote still starts. It throws `GitUnanswered` when git ran out of time. It runs on the state queue.
  func requireStartRepositories(_ session: Session) throws {
    guard !session.started, let key = session.siteKey, let saved = session.startRepositories?.value else { return }
    let site = try remoteSite(key)
    let current = try repositories(at: saved.folder, on: site)
    guard Set(current.map { $0.lowercased() }) != Set(saved.names.map { $0.lowercased() }) else { return }
    let remotes = try notingUnsentStart(session.id) {
      try site.scoped("the remotes of \(session.cwd)") {
        // The default limit of a git read is too long for the state queue.
        let quick = CheckedSite($0.site, machine: $0.site.machine, gitSeconds: RemoteSite.commandSeconds)
        return try githubRemotes(session.cwd, at: quick)
      }
    }
    for name in saved.names where !remotes.contains(name.lowercased()) {
      throw APIError(
        "\(session.mention) was started for \(name), but the repos of \(key.host) in \(home.config) changed since, and \(session.cwd) on \(key.host) has no remote on github.com for \(name)"
      )
    }
  }
}
