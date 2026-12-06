import Foundation

/// A repo where a git read ran past its timeout. sbd starts no git read there until `retryAt`.
public struct GitStall: Codable, Equatable, Sendable {
  /// The repo's common git folder, or the folder that git ran in when sbd can't find that.
  public var repo: String
  /// nil for this Mac.
  public var host: String?
  /// The git command that ran past its timeout, without `git -C <folder>`.
  public var command: String
  public var seconds: Double
  public var at: Int64
  public var retryAt: Int64

  public init(repo: String, host: String?, command: String, seconds: Double, at: Int64, retryAt: Int64) {
    self.repo = repo
    self.host = host
    self.command = command
    self.seconds = seconds
    self.at = at
    self.retryAt = retryAt
  }

  public func line(now: Int64) -> String {
    let place = host.map { "\(repo) on \($0)" } ?? repo
    return "git \(command) in \(place) didn't answer within \(Int(seconds)) s \(ago(at, now: now)) ago. sbd runs no "
      + "git there until it retries \(fromNow(retryAt, now: now)), so its sessions' branch and folder facts may be out "
      + "of date."
  }
}

/// The latest failure of sbd's GitHub requests. `GitHubClient` sets and clears it.
public struct GitHubFailure: Codable, Equatable, Sendable {
  public var error: String
  /// What the user runs to fix it, when sbd knows.
  public var fix: String?
  /// When the first of the failures in a row happened.
  public var since: Int64

  public init(error: String, fix: String? = nil, since: Int64) {
    self.error = error
    self.fix = fix
    self.since = since
  }

  public func line(now: Int64) -> String {
    let error = error.hasSuffix(".") ? String(error.dropLast()) : error
    // The app's banner shows two lines, so the fix comes before the error, which can be long.
    return
      "sbd's GitHub requests have failed for \(ago(since, now: now)), so PR status, checks, and reviews may be out "
      + "of date.\(fix.map { " \($0)" } ?? "") The last error: \(error)."
  }
}

/// Whether sbd's GitHub poll keeps up, for `sb poll --stats`, `sb ls`, `sb triage`, and the app's banner.
public struct PollHealth: Codable, Equatable, Sendable {
  /// Since when no poll has finished, once that is longer than `PollHealth.stalledAfterMs`: the start of the poll
  /// that still runs, else the end of the last poll, else sbd's start.
  public var stalledSince: Int64?
  /// What that poll waits on, such as a git command, or nil when it waits on no git command.
  public var step: String?
  /// When the last poll finished, or nil before the first one since sbd started.
  public var lastPoll: Int64?
  public var stalls: [GitStall]
  public var github: GitHubFailure?

  public init(
    stalledSince: Int64? = nil, step: String? = nil, lastPoll: Int64? = nil, stalls: [GitStall] = [],
    github: GitHubFailure? = nil
  ) {
    self.stalledSince = stalledSince
    self.step = step
    self.lastPoll = lastPoll
    self.stalls = stalls
    self.github = github
  }

  /// How long a poll runs before it counts as stalled: three poll intervals, and at least a minute.
  public static func stalledAfterMs(pollSeconds: Double) -> Int64 { max(60_000, Int64(pollSeconds * 3000)) }

  /// One line for each problem, or none when the poll keeps up.
  public func lines(now: Int64 = nowMs()) -> [String] {
    var out = github.map { [$0.line(now: now)] } ?? []
    if let since = stalledSince {
      out.append(
        since == lastPoll
          ? "sbd's last GitHub poll finished \(ago(since, now: now)) ago, so PR status may be out of date."
          : "sbd's GitHub poll hasn't finished for \(ago(since, now: now))\(step.map { ", waiting on \($0)" } ?? ""), "
            + "so PR status may be out of date.")
    }
    return out + stalls.map { $0.line(now: now) }
  }
}
