import SwitchboardCore
import Testing

/// What the stub claude of a session started with.
extension Instance {
  /// The arguments, after a wait for the stub to start, on the box for a session on a host.
  func launch(_ s: SessionSummary) throws -> String {
    try waitFor(
      "the stub to start",
      fetch: { (s.host == nil ? self.stubArgs() : self.boxStubArgs()).first { $0.contains(s.claudeSessionId) } },
      until: { _ in true })
  }

  func firstPrompt(_ s: SessionSummary) throws -> String {
    try #require(try launch(s).components(separatedBy: " -- ").last)
  }

  /// The last `--permission-mode`, which wins over earlier ones, or nil.
  func launchMode(_ s: SessionSummary) throws -> String? {
    let flags = try launch(s).components(separatedBy: " -- ").first ?? ""
    return flags.components(separatedBy: "--permission-mode ").dropFirst().last?.split(separator: " ").first.map(
      String.init)
  }
}
