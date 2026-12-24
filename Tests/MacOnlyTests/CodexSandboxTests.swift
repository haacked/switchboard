import Foundation
import SwitchboardCore
import Testing

@Suite(.blocking(timeLimit: .seconds(120))) struct CodexSandboxTests {
  /// The codex stub runs the model's shell with sandbox-exec. The shell reaches sbd.sock only with the
  /// socket-only permission profile.
  @Test(arguments: [true, false])
  func theModelsShellReachesSbdOnlyWithTheSocketProfile(_ profile: Bool) throws {
    let c = try StubPane()
    try #"nc -U -w1 "$SB_HOME/sbd.sock" </dev/null && echo connected || echo blocked"#
      .write(toFile: "\(c.base)/probe.sh", atomically: true, encoding: .utf8)
    let listener = try c.listen()
    defer { listener.stop() }
    try c.start(flags: profile ? c.socketProfile : [])

    try c.paste("run probe")
    let post = try c.waitForHook("PostToolUse")

    #expect(post.payload["tool_response"]?.string == (profile ? "connected\n" : "blocked\n"))
  }
}
