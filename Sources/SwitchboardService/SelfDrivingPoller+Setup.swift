import Foundation
import SwitchboardCore

/// Setup checks a key, saves it to the login Keychain, and lists the projects and members that the key can read. Setup
/// runs whether or not the view shows, because setup is how the user gets there.
extension SelfDrivingPoller {
  /// What the stored key can see. It never writes.
  func setup() -> SelfDrivingSetup {
    let s = currentSettings
    do {
      return try Self.setup(key: try PostHogKey.read(security: s.security), appURL: s.appURL)
    } catch {
      return SelfDrivingSetup(keyError: SelfDrivingError(wrapping: error))
    }
  }

  /// Checks a pasted key, and saves it when `save` is true and PostHog knows it. A key that is short on scopes still
  /// saves, because the user adds scopes to the same key in PostHog. Any other answer saves nothing.
  func checkKey(_ text: String, save: Bool) -> SelfDrivingKeyResult {
    let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let s = currentSettings
    guard SelfDriving.isKeyShaped(key) else {
      return refused(
        SelfDrivingError(code: .refused, message: "That doesn't look like a PostHog personal API key."), s)
    }
    var setup: SelfDrivingSetup
    do {
      setup = try Self.setup(key: key, appURL: s.appURL)
    } catch {
      return refused(SelfDrivingError(wrapping: error), s)
    }
    guard save else { return SelfDrivingKeyResult(saved: false, setup: setup) }
    do {
      try PostHogKey.save(key, security: s.security)
    } catch {
      setup.keyError = SelfDrivingError(wrapping: error)
      return SelfDrivingKeyResult(saved: false, setup: setup)
    }
    logLine("self-driving: saved a PostHog key to the login Keychain")
    if s.shown { refreshLater() }
    return SelfDrivingKeyResult(saved: true, setup: setup)
  }

  /// A key that sbd didn't save. The message says so when a key is stored.
  private func refused(_ error: SelfDrivingError, _ s: SelfDrivingSettings) -> SelfDrivingKeyResult {
    var error = error
    let stored = try? Keychain.account(service: SelfDriving.keychainService, security: s.security)
    if stored != nil { error.message += " The saved key is unchanged." }
    return SelfDrivingKeyResult(saved: false, setup: SelfDrivingSetup(keyError: error))
  }

  /// What the key can see. It throws when PostHog doesn't answer for the key, which is the only case in which sbd
  /// must not save it.
  static func setup(key: String, appURL: String) throws -> SelfDrivingSetup {
    let client = try restClient(appURL: appURL, key: key)
    let facts = try client.currentKey()
    let missing = PostHogScopes.missing(held: facts.scopes)
    var setup = SelfDrivingSetup(
      keyError: missing.isEmpty ? nil : .missingScopes(missing), keyLabel: facts.label)
    guard let found = facts.organization else {
      let reason =
        "The key is limited to other organizations than the one you last opened in PostHog. Open one of them in PostHog, then check again."
      setup.projectsError = reason
      setup.membersError = reason
      return setup
    }
    let organization: String
    do {
      organization = try PostHogRESTClient.organizationPath(found)
    } catch {
      setup.keyError = SelfDrivingError(wrapping: error)
      return setup
    }
    setup.organizationId = organization
    // PostHog refuses organization routes to a key that is limited to projects.
    let projects = list("projects", needs: "project:read", missing: missing) {
      facts.scopedTeams.isEmpty
        ? try client.projects(organization: organization) : try client.projects(ids: facts.scopedTeams)
    }
    setup.projects = projects.rows
    let notes = [projects.error, missing.contains("project:read") ? nil : unreturned(facts.scopedTeams, projects.rows)]
    let note = notes.compactMap { $0 }.joined(separator: " ")
    setup.projectsError = note.isEmpty ? nil : note
    guard facts.scopedTeams.isEmpty else {
      setup.membersError =
        "This key is limited to projects, and PostHog lists organization members only for keys with organization access. Use a key with access to the whole organization, or \(SelfDriving.reviewerFlagHint)."
      return setup
    }
    let members = list("reviewers", needs: "organization_member:read", missing: missing) {
      try client.members(of: facts) ?? ([], false)
    }
    setup.members = PostHogREST.sorted(members.rows)
    setup.membersLimited = members.rows.count == 1 && members.rows[0].isKeyOwner
    setup.membersError = members.error
    return setup
  }

  /// The message for the projects that the key names and PostHog didn't return, such as a deleted project, or nil.
  static func unreturned(_ ids: [Int], _ rows: [PostHogProject]) -> String? {
    let missing = ids.prefix(PostHogRESTClient.maxPages).filter { id in !rows.contains { $0.id == id } }
    guard !missing.isEmpty else { return nil }
    let list = missing.map(String.init).joined(separator: ", ")
    return "PostHog didn't return \(missing.count == 1 ? "project" : "projects") \(list), which the key names."
  }

  /// One list that setup reads, unless the key lacks the scope that it needs.
  private static func list<Row>(
    _ what: String, needs scope: String, missing: [String], read: () throws -> (rows: [Row], cut: Bool)
  ) -> (rows: [Row], error: String?) {
    if missing.contains(scope) {
      return ([], "Add the \(PostHogScopes.label(scope)) scope to the key to list its \(what).")
    }
    do {
      let (rows, cut) = try read()
      return (rows, cut ? "The key can read more \(what) than the list shows." : nil)
    } catch {
      return ([], SelfDrivingError(wrapping: error).message)
    }
  }
}
