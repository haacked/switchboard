import Foundation
import SwitchboardCore
import os

/// The claims of a made-up tracker that refuses a call with the id of a claim that no longer holds the item, as PostHog
/// does. Its tools replace those of `ExtensionBench`, and keep their names. It has its own lock, because a tool runs
/// under the fake's.
final class GuardedTickets: Sendable {
  /// What the next start or takeover of an item meets in place of the usual answer.
  enum Race: Sendable {
    /// The server gives the caller this claim, which someone made meanwhile.
    case resumes(JSON)
    /// Someone made this claim meanwhile, so the server refuses the call.
    case loses(JSON)
    /// The server answers an error with this text. `lands` says whether it made the claim before that.
    case fails(String, lands: Bool)
    /// The tool does nothing. It is for a call whose HTTP answer a test replaces.
    case nothing
  }

  private struct State {
    var claims: [String: JSON] = [:]
    var pullRequests: [String: [String]] = [:]
    var races: [String: Race] = [:]
    /// The error of every call of a tool.
    var refusals: [String: String] = [:]
    var unreadable: Set<String> = []
    var phases: [String: String] = [:]
    var count = 0
    var log: [String] = []
    var held: DispatchSemaphore?
    var hooks: [String: @Sendable () -> Void] = [:]
  }

  static let noLongerActive = "409 This claim is no longer active."
  static let since = "2026-12-01T09:00:00Z"
  static let ana = claim("C-ANA", user: "Ana")

  private let state = OSAllocatedUnfairLock(initialState: State())

  /// The user's id in the tracker.
  static let me = "robin-1"

  /// A person's claim, or an agent's with `agent`. `person` is the id of the person, which comes from `user` without it.
  static func claim(
    _ id: String?, user: String? = nil, agent: String? = nil, kind: String? = nil, person: String? = nil
  ) -> JSON {
    [
      "person": (person ?? user.map { "\($0.lowercased())-1" }).map(JSON.string) ?? .null,
      "id": id.map(JSON.string) ?? .null, "user": user.map(JSON.string) ?? .null,
      "agent": agent.map(JSON.string) ?? .null, "kind": .string(kind ?? (agent == nil ? "user" : "agent")),
      "since": .string(since),
    ]
  }

  /// The claim of a Switchboard, which names no person without `person`.
  static func sbds(_ id: String?, person: String? = nil) -> JSON { claim(id, agent: "Switchboard", person: person) }

  // MARK: What the tracker holds

  func claim(_ key: String) -> JSON? { state.withLock { $0.claims[key] } }

  func setClaim(_ key: String, _ claim: JSON?) { state.withLock { $0.claims[key] = claim } }

  /// Gives the claim another person's name, and keeps its id.
  func rename(_ key: String, to user: String) {
    state.withLock {
      var claim = $0.claims[key]?.object ?? [:]
      claim["user"] = .string(user)
      $0.claims[key] = .object(claim)
    }
  }

  /// Gives the item a phase of its own. Without one, an item with a claim is TAKEN and another one is OPEN.
  func setPhase(_ key: String, _ phase: String) { state.withLock { $0.phases[key] = phase } }

  func pullRequests(_ key: String) -> [String] { state.withLock { $0.pullRequests[key] ?? [] } }

  func next(_ key: String, _ race: Race) { state.withLock { $0.races[key] = race } }

  /// Makes every call of the tool an error with this text, or none for nil. The tool then changes nothing.
  func refuse(_ tool: String, _ why: String?) { state.withLock { $0.refusals[tool] = why } }

  func setUnreadable(_ key: String, _ isUnreadable: Bool) {
    state.withLock { if isUnreadable { $0.unreadable.insert(key) } else { $0.unreadable.remove(key) } }
  }

  /// Runs `body` once, when the next call of the tool for the item has reached the server and isn't answered yet.
  func duringNext(_ tool: String, _ key: String, _ body: @escaping @Sendable () -> Void) {
    state.withLock { $0.hooks["\(tool) \(key)"] = body }
  }

  /// The calls, oldest first, such as `drop_ticket T-1 C-1`. A call that `refuse` refuses is there too. Unlike the
  /// fake's log, a test can read it while `holdEnds` holds a call.
  var log: [String] { state.withLock { $0.log } }

  func calls(_ tool: String, _ key: String) -> [String] { log.filter { $0.hasPrefix("\(tool) \(key) ") } }

  /// The ids that the ends of the item named, oldest first.
  func ends(_ key: String) -> [String] {
    calls("drop_ticket", key).map { String($0.dropFirst("drop_ticket \(key) ".count)) }
  }

  /// Holds each later end until `releaseEnds`. The fake answers nothing meanwhile.
  func holdEnds() { state.withLock { $0.held = DispatchSemaphore(value: 0) } }

  func releaseEnds() {
    state.withLock { state in
      state.held?.signal()
      state.held = nil
    }
  }

  // MARK: The tools

  /// Logs the call and returns its item. It throws the error that a test set for the tool.
  private func begin(_ tool: String, _ args: JSON, _ rest: String = "") throws -> String {
    let key = args["key"]?.string ?? "none"
    let (refusal, hook) = state.withLock {
      $0.log.append("\(tool) \(key) \(args["claim"]?.string ?? "none")\(rest)")
      return ($0.refusals[tool], $0.hooks.removeValue(forKey: "\(tool) \(key)"))
    }
    hook?()
    if let refusal { throw TestError(description: refusal) }
    return key
  }

  private func answer(_ key: String) -> JSON {
    var row = ExtensionBench.row(key, "Ticket \(key)").object ?? [:]
    row["assignee"] = claim(key) ?? .null
    row["phase"] = .string(state.withLock { $0.phases[key] } ?? (claim(key) == nil ? "OPEN" : "TAKEN"))
    return .object(row)
  }

  private func take(_ key: String, over old: String?) throws -> JSON {
    try state.withLock { state in
      func land() {
        state.count += 1
        state.claims[key] = Self.sbds("C-\(state.count)", person: Self.me)
      }
      switch state.races.removeValue(forKey: key) {
      case .resumes(let claim): state.claims[key] = claim
      case .loses(let claim):
        state.claims[key] = claim
        throw TestError(description: "409 The ticket already has an active claim.")
      case .fails(let why, let lands):
        if lands { land() }
        throw TestError(description: why)
      case .nothing: break
      case nil:
        guard state.claims[key]?["id"]?.string == old else {
          throw TestError(description: "409 The ticket already has an active claim.")
        }
        land()
      }
    }
    return answer(key)
  }

  private func requireActive(_ key: String, _ args: JSON) throws {
    guard let id = claim(key)?["id"]?.string, args["claim"]?.string == id else {
      throw TestError(description: Self.noLongerActive)
    }
  }

  func serve(on fake: FakeMCP) {
    fake.addRefusing("read_ticket") { [self] args in
      let key = try begin("read_ticket", args)
      if state.withLock({ $0.unreadable.contains(key) }) { throw TestError(description: "the ticket can't be read") }
      return answer(key)
    }
    fake.addRefusing("take_ticket") { [self] args in try take(begin("take_ticket", args), over: nil) }
    fake.addRefusing("take_over_ticket") { [self] args in
      try take(begin("take_over_ticket", args), over: args["claim"]?.string)
    }
    fake.addRefusing("add_ticket_link") { [self] args in
      let url = args["url"]?.string ?? "none"
      let key = try begin("add_ticket_link", args, " \(url)")
      try requireActive(key, args)
      state.withLock { $0.pullRequests[key, default: []].append(url) }
      return ["linked": .string(url)]
    }
    fake.addRefusing("drop_ticket") { [self] args in
      let key = try begin("drop_ticket", args)
      if let held = state.withLock({ $0.held }) { _ = held.wait(timeout: .now() + 25) }
      try requireActive(key, args)
      setClaim(key, nil)
      return ["dropped": .string(key)]
    }
  }

  // MARK: The manifest

  /// The keys of a manifest for these tools. Without `guarded`, only that key of the link differs. `changes` go over
  /// the keys of the link. `me` is the setting that holds the user's id, and nil leaves it empty. `when` is the phase
  /// that an item with a holder has.
  static func manifest(
    guarded: Bool = true, _ changes: [String: JSON] = [:], me: String? = me, when phase: String? = nil
  ) -> [String: JSON] {
    var setting: [String: JSON] = ["key": "me", "label": "Me", "type": "string"]
    if let me { setting["default"] = .string(me) } else { setting["optional"] = true }
    var holder: [String: JSON] = [
      "name": "$.assignee.user", "since": "$.assignee.since", "claim": "$.assignee.id",
      "you": ["value": "$.assignee.person", "equals": "{setting.me}"],
      "ours": [
        ["path": "$.assignee.kind", "equals": "agent"], ["path": "$.assignee.agent", "equals": "Switchboard"],
      ],
    ]
    if let phase { holder["when"] = ["path": "$.phase", "equals": .string(phase)] }
    let end: JSON = [["tool": "drop_ticket", "args": ["key": "{item.id}", "claim": "{link.token}"]]]
    var link: [String: JSON] = [
      "start": [["tool": "take_ticket", "args": ["key": "{item.id}"]]],
      "startToken": "$.assignee.id",
      "takeover": [["tool": "take_over_ticket", "args": ["key": "{item.id}", "claim": "{holder.claim}"]]],
      "pullRequest": [
        ["tool": "add_ticket_link", "args": ["key": "{item.id}", "claim": "{link.token}", "url": "{pr.url}"]]
      ],
      "endWithPullRequest": end, "endMerged": end, "endWithoutPullRequest": end,
    ]
    if guarded {
      link["guarded"] = true
      link["refusals"] = ["missing the required scope"]
    }
    return [
      "detail": [
        "tool": "read_ticket", "args": ["key": "{item.id}"], "holder": .object(holder),
      ],
      "settings": [.object(setting)],
      "link": .object(link.merging(changes) { $1 }),
    ]
  }
}
