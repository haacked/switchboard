import CryptoKit
import Foundation

/// One workspace of `coder list -o json`.
public struct CoderWorkspace: Equatable, Sendable {
  public var name: String
  public var id: String
  /// The workspace owner's Coder user name, from `owner_name`.
  public var owner: String
  /// `latest_build.status`, such as running, stopped, starting, or failed.
  public var status: String
  /// `latest_build.transition`: start, stop, or delete.
  public var transition: String
  public var buildNumber: Int
  /// The agents of every resource of the latest build. A stopped box lists none.
  public var agents: [JSON]

  /// The workspaces of `coder list -o json`, in its order. It throws for output that is not an array, and for any
  /// element without a string `id`, `name`, and `owner_name`, or without a `latest_build` object that holds a
  /// whole `build_number` and a string `status` and `transition`. One bad element refuses the whole list, so sbd
  /// never acts on a part of it.
  public static func parse(_ data: Data) throws -> [CoderWorkspace] {
    guard let list = JSON.parse(String(decoding: data, as: UTF8.self))?.array else {
      throw APIError("coder list printed something other than a JSON array")
    }
    return try list.enumerated().map { index, element in
      func field<T>(_ value: JSON?, _ read: (JSON) -> T?, _ name: String) throws -> T {
        guard let value, let read = read(value) else {
          throw APIError("coder list's workspace \(index + 1) has no \(name)")
        }
        return read
      }
      let build = try field(element["latest_build"], \.object, "latest_build object")
      let resources = build["resources"]?.array ?? []
      return CoderWorkspace(
        name: try field(element["name"], \.string, "name"), id: try field(element["id"], \.string, "id"),
        owner: try field(element["owner_name"], \.string, "owner_name"),
        status: try field(build["status"], \.string, "latest_build.status"),
        transition: try field(build["transition"], \.string, "latest_build.transition"),
        buildNumber: try field(build["build_number"], \.int, "whole latest_build.build_number"),
        agents: resources.flatMap { $0["agents"]?.array ?? [] })
    }
  }

  /// The command that deletes the workspace `name`, in backticks, for a line that tells the user to run it.
  public static func deleteCommand(_ name: String) -> String { "`coder delete \(name) --yes`" }
}

/// The argv of `hogli devbox:start` for a workspace. hogli takes a label or `@user`, never a full workspace name,
/// so a full name passed to it would name another workspace.
public enum HogliStart {
  private static let refusalEnd = "and sbd starts only hogli's devboxes"

  /// Whether the text is the refusal that `argv` throws.
  public static func refuses(_ text: String) -> Bool { text.hasSuffix(", \(refusalEnd)") }

  /// The argv that starts `workspace`, owned by `owner`, or creates it with `create`. A name that ends in `-eu`
  /// is in eu-central-1, and any other in us-east-1. The default box `devbox-<owner>[-eu]` starts as `@<owner>`, and
  /// `devbox-<owner>-<label>[-eu]` as its label. It throws for any other name, and for a label that hogli would
  /// not take.
  public static func argv(workspace: String, owner: String, create: Bool) throws -> [String] {
    let refusal = APIError("\(workspace) is not one of \(owner)'s hogli devboxes, \(refusalEnd)")
    guard isName(owner) else { throw refusal }
    let base = "devbox-\(owner)"
    var name = workspace
    var region = "us-east-1"
    if name.hasSuffix("-eu") {
      name.removeLast(3)
      region = "eu-central-1"
    }
    let target: String
    if name == base {
      target = "@\(owner)"
    } else if name.hasPrefix(base + "-") {
      let label = String(name.dropFirst(base.count + 1))
      guard isLabel(label) else { throw refusal }
      target = label
    } else {
      throw refusal
    }
    return ["devbox:start", target] + (create ? ["--no-start-app"] : []) + ["--region", region]
  }

  /// hogli's label rule: lowercase letters, digits, and -, starting and ending with a letter or digit, and never
  /// `eu` or ending in `-eu`, which hogli reads as the region.
  private static func isLabel(_ label: String) -> Bool {
    guard isName(label), label.last != "-", label != "eu", !label.hasSuffix("-eu") else { return false }
    return label.unicodeScalars.allSatisfy { !CharacterSet.uppercaseLetters.contains($0) }
  }

  /// Letters, digits, and -, starting with a letter or digit. It compares Unicode scalars, so a newline or a
  /// letter with a mark never passes.
  private static func isName(_ text: String) -> Bool {
    let allowed = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-".unicodeScalars
    guard let first = text.unicodeScalars.first, first != "-" else { return false }
    return text.unicodeScalars.allSatisfy(allowed.contains)
  }

  /// The last line of hogli's output that holds text, without terminal codes, or nil when there is none. hogli
  /// prints its error last.
  public static func lastLine(_ output: String) -> String? {
    lines(output).last { !$0.isEmpty }
  }

  /// Whether hogli's output shows that its run created `workspace`. `devbox:start` prints "Creating devbox '<name>' ("
  /// only when its own read of Coder found no such workspace, and then runs `coder create`. After that line, either
  /// hogli's "Created." or coder's "watch build:" error shows that the create call made the workspace. coder reaches
  /// "watch build" only after coderd created the workspace, and hogli prints coder's output when the build fails. A
  /// create that coderd refused, such as one that lost a race for the name, prints neither.
  public static func created(_ workspace: String, output: String) -> Bool {
    let all = lines(output)
    guard let creating = all.firstIndex(where: { $0.hasPrefix("Creating devbox '\(workspace)' (") }) else {
      return false
    }
    // coder prints an API error of the watch as "error: Trace=[watch build: …]".
    return all[(creating + 1)...].contains {
      $0 == "Created." || ($0.hasPrefix("error: ") && $0.contains("watch build: "))
    }
  }

  /// hogli's output as lines without terminal codes, each trimmed of spaces.
  private static func lines(_ output: String) -> [String] {
    stripTerminalCodes(output).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
  }
}

/// When sbd starts a box again after a failed start: 5 minutes after the first failure, 10 after the second,
/// and 20 after each later one, while less than an hour has passed since the first.
public enum BoxStartSchedule {
  private static let minute: Int64 = 60_000
  /// How long after the first failure sbd stops trying.
  public static let giveUpMs: Int64 = 60 * minute

  /// The time of the next start after the failure count `failures` at `now`, or nil to give up.
  public static func next(failures: Int, firstFailureAt: Int64, now: Int64) -> Int64? {
    guard now - firstFailureAt < giveUpMs else { return nil }
    return now + (failures <= 1 ? 5 : failures == 2 ? 10 : 20) * minute
  }

  /// The count and the first failure's time after one more failure at `now`, and the time of the next start, or
  /// nil to give up. `failures` and `firstFailureAt` are the values before this failure.
  public static func afterFailure(failures: Int, firstFailureAt: Int64?, now: Int64) -> (
    failures: Int, firstFailureAt: Int64, retryAt: Int64?
  ) {
    let first = firstFailureAt ?? now
    return (failures + 1, first, next(failures: failures + 1, firstFailureAt: first, now: now))
  }
}

/// hogli's `label_budget` and `derive_label` (`worktree.py`): the label of the devbox that a branch gets, which keeps
/// the workspace's name within Coder's 32 characters.
public enum BoxLabel {
  private static let nameLimit = 32
  private static let hashLength = 4
  private static let euRegion = "eu-central-1"

  /// The label of the devbox that `owner` gets for `branch` in `region`. It drops a `worktree-`, `worktree/`, and
  /// `<owner>/` prefix in that order, lowercases, and replaces each run of characters other than a to z and 0 to 9
  /// with one -. A label that is empty, too long, or reads as the region gets the first 4 hex digits of the branch's
  /// SHA-256, after as much of it as fits. It throws when the owner's name leaves room for fewer than 4 characters.
  public static func derive(branch: String, owner: String, region: String) throws -> String {
    let budget =
      nameLimit - "devbox-\(owner)-".unicodeScalars.count - (region == euRegion ? "-eu".unicodeScalars.count : 0)
    guard budget >= hashLength else {
      throw APIError(
        "the Coder user name \(owner) leaves room for \(max(budget, 0)) characters of a devbox label, and a label "
          + "needs \(hashLength)")
    }
    var lowered = Array(branch.lowercased().unicodeScalars)
    for prefix in ["worktree-", "worktree/", "\(owner.lowercased())/"].map({ Array($0.unicodeScalars) }) {
      if lowered.count > prefix.count, lowered.starts(with: prefix) { lowered.removeFirst(prefix.count) }
    }
    var slug = ""
    var inRun = false
    for scalar in lowered {
      if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) {
        slug.unicodeScalars.append(scalar)
        inRun = false
      } else if !inRun {
        slug.append("-")
        inRun = true
      }
    }
    slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    let reserved = slug == "eu" || slug.hasSuffix("-eu")
    if !slug.isEmpty, slug.count <= budget, !reserved { return slug }
    let digest = SHA256.hash(data: Data(branch.utf8)).map { String(format: "%02x", $0) }.joined().prefix(hashLength)
    let stemLength = budget - hashLength - 1
    var stem = stemLength > 0 ? String(slug.prefix(stemLength)) : ""
    while stem.hasSuffix("-") { stem.removeLast() }
    return stem.isEmpty ? String(digest) : "\(stem)-\(digest)"
  }

  /// The name of the workspace with the label: `devbox-<owner>-<label>`, with `-eu` in eu-central-1.
  public static func workspace(label: String, owner: String, region: String) -> String {
    "devbox-\(owner)-\(label)\(region == euRegion ? "-eu" : "")"
  }

  /// The name of the workspace with the label in the region other than `region`.
  public static func twin(label: String, owner: String, region: String) -> String {
    workspace(label: label, owner: owner, region: region == euRegion ? "us-east-1" : euRegion)
  }
}

/// The devbox that a perSession host made for one session. A session that an older sbd stored has none.
public struct BoxRecord: Codable, Equatable, Sendable {
  public var workspace: String
  /// Coder's id of the workspace. sbd sets it only when `coder list` lacked the workspace's name before sbd created
  /// it, so a record without one means that sbd did not create a workspace for the session.
  public var id: String?
  /// True once sbd read the workspace running with an agent. Such a box may hold work.
  public var ran: Bool
  /// The failed creations of the box, which `BoxStartSchedule` reads.
  public var failures: Int
  public var firstFailureAt: Int64?
  /// When the creation's next attempt runs, or nil while none waits. A restart keeps it.
  public var retryAt: Int64?
  /// When sbd deleted the workspace.
  public var deletedAt: Int64?

  public init(
    workspace: String, id: String? = nil, ran: Bool = false, failures: Int = 0, firstFailureAt: Int64? = nil,
    retryAt: Int64? = nil, deletedAt: Int64? = nil
  ) {
    self.workspace = workspace
    self.id = id
    self.ran = ran
    self.failures = failures
    self.firstFailureAt = firstFailureAt
    self.retryAt = retryAt
    self.deletedAt = deletedAt
  }
}

/// The rule for deleting a per-session workspace that failed at its creation, without the checks that show a box
/// holds no work. Coder lists no earlier builds, so only a failed build 1 shows that no build succeeded.
public enum FailedBoxDelete {
  /// Why sbd may not delete the record's workspace, or nil when it may. It also returns nil when `listed` lacks the
  /// workspace, which is then already gone. `listed` is a fresh read of `coder list` that exited 0 and parsed. sbd
  /// may delete only when no hogli run for the box is in flight and the workspace is listed under the record's name
  /// with the record's id, at build 1, failed on a start, with no agent, and sbd never read it running.
  public static func refusal(record: BoxRecord, listed: [CoderWorkspace], hogliRunning: Bool) -> String? {
    let name = record.workspace
    if hogliRunning { return "hogli runs for \(name)" }
    if let id = record.id, let other = listed.first(where: { $0.id == id && $0.name != name }) {
      return "coder list shows the id of \(name) on \(other.name)"
    }
    guard let workspace = listed.first(where: { $0.name == name }) else { return nil }
    guard let id = record.id else { return "sbd didn't create \(name) for this session" }
    if workspace.id != id { return "coder list shows \(name) with an id other than the one sbd recorded" }
    if record.ran { return "sbd saw \(name) run" }
    if workspace.buildNumber != 1 { return "coder list shows \(name) at build \(workspace.buildNumber)" }
    if workspace.status != "failed" { return "coder list shows \(name) as \(workspace.status)" }
    if workspace.transition != "start" { return "the last build of \(name) was a \(workspace.transition)" }
    if !workspace.agents.isEmpty { return "coder list shows an agent on \(name)" }
    return nil
  }

  /// The line of a workspace that sbd kept because `refusal` says it can't show that the workspace never ran.
  public static func kept(_ workspace: String, because refusal: String) -> String {
    "\(refusal). sbd can't show that \(workspace) never ran, so it kept it. Check it and delete it with "
      + CoderWorkspace.deleteCommand(workspace)
  }
}

/// What a session's last `box` event says about its host's devbox. `link_up` and the next `box` event replace it.
public struct BoxFact: Codable, Equatable, Sendable {
  public enum State: String, Codable, Sendable {
    /// hogli runs for the box, or Coder lists it as starting.
    case starting
    /// The box is stopped, and the host's `autoStart` is off or nothing asked sbd to start the box.
    case stopped
    /// A start failed, and sbd tries again at `retryAt`.
    case retrying
    /// sbd gave up on the box until `sb host connect`, or the box is one that sbd never starts or creates.
    case failed
  }

  public var workspace: String
  public var state: State
  /// One line, from hogli or from sbd.
  public var error: String?
  public var retryAt: Int64?

  public init(workspace: String, state: State, error: String? = nil, retryAt: Int64? = nil) {
    self.workspace = workspace
    self.state = state
    self.error = error
    self.retryAt = retryAt
  }

  /// The fact of a `box` event's data, or nil for data without a workspace and a known state.
  public init?(_ data: JSON) {
    guard let workspace = data["workspace"]?.string, let state = data["state"]?.string.flatMap(State.init(rawValue:))
    else { return nil }
    self.init(
      workspace: workspace, state: state, error: data["error"]?.string, retryAt: data["retry_at"]?.int.map(Int64.init))
  }

  /// The data of the `box` event.
  public var data: JSON {
    var data: [String: JSON] = ["workspace": .string(workspace), "state": .string(state.rawValue)]
    if let error { data["error"] = .string(error) }
    if let retryAt { data["retry_at"] = .number(Double(retryAt)) }
    return .object(data)
  }

  /// The error of a stopped box whose host has `autoStart` on, while no session or request asks sbd to start it.
  public static let unasked = "no message or request asked sbd to start it"

  /// The fact of a workspace that Coder lists as deleting or deleted, or that `coder list` doesn't list, as the
  /// status `absent`.
  public static func gone(_ workspace: String, status: String) -> BoxFact {
    BoxFact(workspace: workspace, state: .failed, error: goneError(workspace, status))
  }

  private static func goneError(_ workspace: String, _ status: String) -> String {
    status == "absent" ? "coder list lists no workspace \(workspace)" : "coder list shows \(workspace) as \(status)"
  }

  /// The session's reason line while the fact holds. `host` is the host's name in config.json. `sb host connect`
  /// refuses a perSession host, so the line of a per-session box names `sb open` instead. The line of a failed
  /// per-session box is the failure alone.
  public func reason(host: String, now: Int64, perSession: Bool = false) -> String {
    let failure = "\(workspace) didn't start: \(error ?? "no error text")"
    let text: String
    switch state {
    case .starting: text = "Starting \(workspace)"
    case .stopped where perSession:
      text =
        error.map { "\(workspace) is stopped, and \($0). Send a message or run `sb open` on the session" }
        ?? "\(workspace) is stopped, and autoStart is off. Run `sb open` on the session to start it"
    case .stopped:
      text =
        error.map {
          "\(workspace) is stopped, and \($0). Send a message, run `sb open`, or run `sb host connect \(host)`"
        }
        ?? "\(workspace) is stopped, and autoStart is off. Run `sb host connect \(host)`"
    case .retrying:
      let at = retryAt.map { SnoozePresets.shortTime(until: $0, now: now, zone: .current) } ?? "a later tick"
      text = "\(failure). Tries again at \(at)"
    case .failed:
      text = perSession ? failure : fix(host: host) ?? "\(failure). Run `sb host connect \(host)` to try again."
    }
    return oneLine(stripTerminalCodes(text), max: 300)
  }

  /// The line of a request that needs the host but runs no claude, which sbd refuses without starting the box.
  /// `session` is the id of the session whose per-session box the fact is about. It is nil for a shared host.
  public func refusal(host: String, now: Int64, session: String? = nil) -> String {
    guard state == .stopped else { return reason(host: host, now: now, perSession: session != nil) }
    guard let session else { return "\(workspace) is stopped. Run `sb host connect \(host)` to start it" }
    return "\(workspace) is stopped. Run `sb open \(session)` to start it"
  }

  /// What the user does about a box that sbd refuses to start or create. `sb host connect` refuses it too.
  private func fix(host: String) -> String? {
    guard let error else { return nil }
    let connect = "then run `sb host connect \(host)`"
    switch error {
    case Self.goneError(workspace, "absent"):
      return "\(workspace) doesn't exist. Create it with `hogli devbox:start`, \(connect)"
    case Self.goneError(workspace, "deleted"):
      return "\(workspace) was deleted. Create it again with `hogli devbox:start`, \(connect)"
    case Self.goneError(workspace, "deleting"):
      return "\(workspace) is being deleted. Once `coder list` no longer lists it, create it again with "
        + "`hogli devbox:start`, \(connect)"
    case _ where HogliStart.refuses(error):
      return "\(error). Set the host's `workspace` in config.json to one of your own hogli devboxes"
    default:
      return nil
    }
  }
}
