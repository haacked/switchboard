import Foundation

/// The shell command that a Working session waits on. The app shows Claude's description of it as the session's status.
public struct RunningCommand: Codable, Equatable, Sendable {
  /// The app reads every session's summary each second, so both texts have a cap.
  static let commandMax = 1000
  static let descriptionMax = 100

  public var command: String
  /// What Claude says the command does, on one line, or nil when the call has no description.
  public var description: String?

  public init(command: String, description: String? = nil) {
    self.command = command
    self.description = description
  }

  /// Nil when `call` is not a shell command.
  public init?(_ call: ToolCall) { self.init(tool: call.tool, input: call.input) }

  init?(tool: String, input: JSON?) {
    guard tool == "Bash", let command = input?["command"]?.string else { return nil }
    // Counting the characters of a long command reads all of it.
    self.command = truncated(String(command.prefix(Self.commandMax + 1)), max: Self.commandMax)
    let line = oneLine(input?["description"]?.string ?? "", max: Self.descriptionMax)
    description = line.isEmpty ? nil : line
  }
}

extension SessionSummary {
  /// The reason as the header, the Inbox card, and the hover card show it: `Attention.plainReason`, with Claude's
  /// description in place of a running command.
  public var plainReason: String {
    Attention.plainReason(reason, working: state == .working, description: runningCommand?.description)
  }
}
