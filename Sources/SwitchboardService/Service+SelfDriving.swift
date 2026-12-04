import Foundation
import SwitchboardCore

/// The Self-driving view: PostHog self-driving inbox reports, which `SelfDrivingPoller` caches.
extension Service {
  /// The requests that read the cache or save the settings. They run on the state queue.
  func selfDrivingRequest(_ op: String, _ args: JSON) throws -> JSON {
    let poller = try requireSelfDriving()
    switch op {
    case "selfdriving":
      return try JSON(encoding: selfDrivingList(poller.list()))
    case "selfdriving-settings":
      let changes = try Self.selfDrivingChanges(args)
      var saved = SelfDrivingSettings()
      try updateSettings { settings in
        var section: [String: JSON] = [:]
        if let existing = settings["selfDriving"] {
          guard let object = existing.object else {
            throw APIError("config.json's selfDriving isn't a JSON object, so sbd can't save the settings there")
          }
          section = object
        }
        section.merge(changes) { $1 }
        do {
          saved = try JSONCoding.convert(JSON.object(section), to: SelfDrivingSettings.self)
        } catch {
          throw APIError("config.json's selfDriving has a bad value, so sbd didn't save the settings: \(error)")
        }
        settings["selfDriving"] = .object(section)
      }
      poller.update(saved)
      if saved.shown { poller.refreshLater() }
      return try JSON(encoding: selfDrivingList(poller.list()))
    default:
      throw APIError("unknown request \(op)")
    }
  }

  /// The requests that wait on PostHog. They run off the state queue.
  func selfDrivingWorkRequest(_ op: String, _ args: JSON, origin: RequestOrigin, caller: Caller) throws -> JSON {
    if op == "selfdriving-start", args["takeoverClaimId"]?.string != nil {
      try requireUserTakeover(args, origin: origin, caller: caller)
    }
    let poller = try requireSelfDriving()
    switch op {
    case "selfdriving-refresh":
      let list = poller.refresh(olderThan: Self.maxAgeMs(args))
      return try JSON(encoding: queue.sync { selfDrivingList(list) })
    case "selfdriving-report":
      return try JSON(encoding: poller.report(id: args["id"]?.string ?? ""))
    case "selfdriving-run":
      return try JSON(encoding: poller.run(id: args["id"]?.string ?? ""))
    case "selfdriving-setup":
      return try JSON(encoding: poller.setup())
    case "selfdriving-start":
      return try JSON(encoding: requireClaims().start(args))
    case "selfdriving-release":
      return try requireClaims().release(args)
    case "selfdriving-key":
      guard let key = args["key"]?.string else { throw APIError("selfdriving-key needs the key") }
      // The error leaves out the value, because a client that misplaces the key would see it echoed.
      if let save = args["save"], save.bool == nil { throw APIError("save is true or false") }
      return try JSON(encoding: poller.checkKey(key, save: args["save"]?.bool ?? false))
    default:
      throw APIError("unknown request \(op)")
    }
  }

  /// Throws unless the user sent the takeover, as `requireUser` decides: the app, or `sb` in a terminal outside
  /// every session pane. PostHog tells the holder about a takeover, so neither a session nor sbd's own code sends one.
  /// The check leaves out `group`, because here it names the new session's project and not a project chat's scope.
  /// Without a fresh read of the panes, sbd can't tell a session's pane from a terminal, so it refuses.
  private func requireUserTakeover(_ args: JSON, origin: RequestOrigin, caller: Caller) throws {
    var checked = args.object ?? [:]
    checked["group"] = nil
    let fresh = buildSnapshot()
    try queue.sync {
      guard let fresh else {
        throw APIError(
          "only you can take over a report's claim, and sbd can't read tmux's panes to tell whether the request comes from a session, so it took nothing over. Try again"
        )
      }
      install(fresh)
      do {
        try requireUser(.object(checked), origin: origin, caller: caller)
      } catch {
        throw APIError(
          "only you can take over a report's claim, from the app or from sb in a terminal outside Switchboard, so sbd took nothing over"
        )
      }
    }
  }

  /// The claims, and with them the reader, which sbd starts together.
  private func requireClaims() throws -> SelfDrivingClaims {
    guard let selfDrivingClaims else { throw APIError("sbd's self-driving reader hasn't started") }
    return selfDrivingClaims
  }

  private func requireSelfDriving() throws -> SelfDrivingPoller { try requireClaims().poller }

  /// The list with the count of claims that wait to be released. It runs on the state queue.
  private func selfDrivingList(_ list: SelfDrivingList) -> SelfDrivingList {
    var list = list
    list.claimsToRelease = selfDrivingClaims?.waiting()
    return list
  }

  /// The live session that works on the report, by the report's id in any case. It runs on the state queue.
  func sessionWorking(onReport id: String) -> String? {
    entries.first { $0.value.session.selfDrivingReport?.matches(id) == true }?.key
  }

  /// The `selfDriving` keys that the request sets. It throws for a bad value and names it, so sbd saves nothing.
  static func selfDrivingChanges(_ args: JSON) throws -> [String: JSON] {
    var changes: [String: JSON] = [:]
    if let value = args["enabled"] {
      guard let on = value.bool else { throw APIError("enabled is true or false, not \(value.text)") }
      changes["enabled"] = .bool(on)
    }
    if let value = args["projectId"] {
      guard let id = value.int, id > 0 else {
        throw APIError("the project id is a whole number above 0, not \(value.text)")
      }
      changes["projectId"] = .number(Double(id))
    }
    if let value = args["reviewers"] {
      guard let reviewers = value.strings?.map({ $0.trimmingCharacters(in: .whitespaces) }) else {
        throw APIError("reviewers is a list of PostHog user UUIDs")
      }
      if let bad = reviewers.first(where: { UUID(uuidString: $0) == nil }) {
        throw APIError("\(bad) isn't a PostHog user UUID")
      }
      changes["reviewers"] = .array(reviewers.map(JSON.string))
    }
    if let value = args["tags"] {
      guard let tags = value.strings?.map({ $0.trimmingCharacters(in: .whitespaces) }) else {
        throw APIError("tags is a list of report tags")
      }
      guard !tags.isEmpty, !tags.contains(where: \.isEmpty) else {
        throw APIError("name at least one tag, and give every tag some text")
      }
      changes["tags"] = .array(tags.map(JSON.string))
    }
    return changes
  }
}
