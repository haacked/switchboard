import Foundation

/// The text that the app holds for a stopped session, which `type-held` types into claude's prompt.
public enum HeldText {
  /// The text with each CRLF and CR as LF, and without the other control characters except tab. An ESC in the text
  /// could end the bracketed paste. `CharacterSet.controlCharacters` also holds the format characters that join
  /// emoji, so this checks the general category.
  public static func cleaned(_ text: String) -> String {
    var cleaned = String.UnicodeScalarView()
    var afterReturn = false
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\r": cleaned.append("\n")
      case "\n" where afterReturn: break
      case "\n", "\t": cleaned.append(scalar)
      default: if scalar.properties.generalCategory != .control { cleaned.append(scalar) }
      }
      afterReturn = scalar == "\r"
    }
    return String(cleaned)
  }

  public enum Outcome: String, Codable, Sendable {
    case typed
    /// sbd typed nothing and may type the text later.
    case wait
    /// sbd typed nothing and won't type the text.
    case refused
  }

  /// What sbd answers to `type-held`.
  public struct Reply: Codable, Equatable, Sendable {
    public var outcome: Outcome
    /// On `wait` and `typed`, the launch that sbd checked. The app's next request names it, so a later launch never
    /// gets the text.
    public var launch: Int64?
    /// On `refused`, a sentence that never holds the text.
    public var reason: String?
    /// On `typed`, a time at or before sbd's last check that claude's pane was alive, in ms since 1970. A list of
    /// sessions that the app asked for later is newer than this reply.
    public var at: Int64?
    /// On `typed`, the pid of the claude that sbd checked. A newer list of sessions that shows another claude, or
    /// none, says that the keys after the request would reach something else.
    public var pid: Int?

    public init(outcome: Outcome, launch: Int64? = nil, reason: String? = nil, at: Int64? = nil, pid: Int? = nil) {
      self.outcome = outcome
      self.launch = launch
      self.reason = reason
      self.at = at
      self.pid = pid
    }
  }
}
