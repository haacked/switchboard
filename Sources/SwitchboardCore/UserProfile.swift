import Foundation

/// What the user wrote about themselves in the You panel. config.json's `profile` holds it, and every session's agent
/// gets it in its launch prompt. A session on a remote host gets it in the launcher that sbd writes on that host. sbd
/// doesn't send it anywhere else.
public struct UserProfile: Codable, Equatable, Sendable {
  public var name: String?
  public var role: String?
  public var pronouns: String?
  /// A time zone identifier, such as America/Los_Angeles.
  public var timeZone: String?
  /// How the user likes to work, in their own words.
  public var notes: String?

  /// The most characters in each one-line field.
  public static let lineLimit = 100
  public static let notesLimit = 2000

  public init(
    name: String? = nil, role: String? = nil, pronouns: String? = nil, timeZone: String? = nil, notes: String? = nil
  ) {
    self.name = name
    self.role = role
    self.pronouns = pronouns
    self.timeZone = timeZone
    self.notes = notes
  }

  public enum CodingKeys: String, CodingKey, CaseIterable {
    case name, role, pronouns, timeZone, notes
  }

  /// A field that isn't a string is skipped with a log line, so one bad field doesn't drop the rest of the profile.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    func field(_ key: CodingKeys) throws -> String? {
      guard let value = try c.decodeIfPresent(JSON.self, forKey: key), value != .null else { return nil }
      guard let text = value.string else {
        logLine("skipping profile.\(key.stringValue): its value must be text")
        return nil
      }
      return text
    }
    self.init(
      name: try field(.name), role: try field(.role), pronouns: try field(.pronouns), timeZone: try field(.timeZone),
      notes: try field(.notes))
    self = normalized()
  }

  /// The profile with each field trimmed and cut to its limit, and an empty field as nil. A one-line field loses its
  /// line breaks, so the prompt block keeps one line for each field.
  public func normalized() -> UserProfile {
    func line(_ s: String?) -> String? {
      let joined = s?.components(separatedBy: .newlines).joined(separator: " ")
      return trimmed(joined, limit: Self.lineLimit)
    }
    return UserProfile(
      name: line(name), role: line(role), pronouns: line(pronouns), timeZone: line(timeZone),
      notes: trimmed(notes, limit: Self.notesLimit))
  }

  private func trimmed(_ s: String?, limit: Int) -> String? {
    guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
    return String(s.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// The block's first line. It says that the profile is background, so the agent doesn't name the user every turn
  /// or rank the notes above the user's messages.
  public static let header =
    "About the user, from their Switchboard profile. This is background only: use it when it is relevant, do not mention it unprompted, and follow their messages, CLAUDE.md, and the task over it:"

  /// The text that a session's launch prompt ends with, or nil when every field is empty.
  public var promptBlock: String? {
    let p = normalized()
    var lines = [
      ("Name", p.name), ("Pronouns", p.pronouns), ("Role", p.role), ("Time zone", p.timeZone),
    ].compactMap { label, value in value.map { "- \(label): \($0)" } }
    if let notes = p.notes {
      lines.append("- Their notes on how they like to work:")
      lines += notes.components(separatedBy: .newlines).map { "  \($0)" }
    }
    guard !lines.isEmpty else { return nil }
    return ([Self.header] + lines).joined(separator: "\n")
  }
}
