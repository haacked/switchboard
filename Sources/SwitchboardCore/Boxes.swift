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
    stripTerminalCodes(output).split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }
  }
}

/// When sbd starts a box again after a failed start: 5 minutes after the first failure, 10 after the second,
/// and 20 after each later one, while less than an hour has passed since the first.
public enum BoxStartSchedule {
  private static let minute: Int64 = 60_000

  /// The time of the next start after the failure count `failures` at `now`, or nil to give up.
  public static func next(failures: Int, firstFailureAt: Int64, now: Int64) -> Int64? {
    guard now - firstFailureAt < 60 * minute else { return nil }
    return now + (failures <= 1 ? 5 : failures == 2 ? 10 : 20) * minute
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

  /// The session's reason line while the fact holds. `host` is the host's name in config.json.
  public func reason(host: String, now: Int64) -> String {
    let failure = "\(workspace) didn't start: \(error ?? "no error text")"
    let text: String
    switch state {
    case .starting: text = "Starting \(workspace)"
    case .stopped:
      text =
        error.map {
          "\(workspace) is stopped, and \($0). Send a message, run `sb open`, or run `sb host connect \(host)`"
        }
        ?? "\(workspace) is stopped, and autoStart is off. Run `sb host connect \(host)`"
    case .retrying:
      let at = retryAt.map { SnoozePresets.shortTime(until: $0, now: now, zone: .current) } ?? "a later tick"
      text = "\(failure). Tries again at \(at)"
    case .failed: text = fix(host: host) ?? "\(failure). Run `sb host connect \(host)` to try again."
    }
    return oneLine(stripTerminalCodes(text), max: 300)
  }

  /// The line of a request that needs the host but runs no claude, which sbd refuses without starting the box.
  public func refusal(host: String, now: Int64) -> String {
    guard state == .stopped else { return reason(host: host, now: now) }
    return "\(workspace) is stopped. Run `sb host connect \(host)` to start it"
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
