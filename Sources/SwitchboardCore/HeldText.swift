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

  /// The most Deletes that one request presses. The app sends none into a batch that is longer, because Claude Code
  /// can show a long paste as one item that a single Delete removes.
  public static let maxDeletes = 200

  /// What sbd answers to `type-held`.
  public struct Reply: Codable, Equatable, Sendable {
    public var outcome: Outcome
    /// On `wait` and `typed`, the launch that sbd checked. The app's next request names it, so a later launch never
    /// gets the text. A `queued` wait has none, because the launch that the text is for hasn't happened.
    public var launch: Int64?
    /// On `refused`, a sentence that never holds the text.
    public var reason: String?
    /// On `typed`, the pane and the process that got the text. The app's next request for the same prompt names it,
    /// so that sbd adds to the text only there.
    public var pane: String?
    /// When the start that waits behind the live cap queued, or else when the start that this launch ran queued. On a
    /// `wait` without `launch`, the start still waits, and the app's next request names it, so that only the claude
    /// of that start gets the text.
    public var queued: Int64?

    public init(
      outcome: Outcome, launch: Int64? = nil, reason: String? = nil, pane: String? = nil, queued: Int64? = nil
    ) {
      self.outcome = outcome
      self.launch = launch
      self.reason = reason
      self.pane = pane
      self.queued = queued
    }
  }
}
