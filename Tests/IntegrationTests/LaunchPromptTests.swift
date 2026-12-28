import Foundation
import SwitchboardCore
import Testing

/// A session that sbd launched with a prompt reads Working until claude takes the prompt or ends.
@Suite(.blocking(timeLimit: .seconds(120))) struct LaunchPromptTests {
  @Test func aHeldLaunchWithAPromptReadsWorkingAndStaysOutOfTheInbox() throws {
    let sbd = try Instance()
    sbd.hold("hold-start")
    let s = try sbd.new(prompt: "hello", name: "held")
    try sbd.waitFor(s.id, "claude to run") { $0.claudePid != nil }

    let held = try sbd.get(s.id)
    #expect(held.state == .working, "\(held.state) \(held.reason)")
    #expect(try !sbd.triage().map(\.id).contains(s.id))

    try sbd.release("hold-start")
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply != nil }
  }

  @Test func aLaunchWithoutAPromptNeedsAFirstPrompt() throws {
    let sbd = try Instance()
    let s = try sbd.new(name: "bare")
    try sbd.waitFor(s.id, "its first prompt card") { $0.state == .needsYou && $0.reason == "give it a first prompt" }
    #expect(try sbd.triage().map(\.id).contains(s.id))
  }

  /// Claude Code sends no UserPromptSubmit for a built-in command such as `/compact`.
  @Test(arguments: ["hello", "/compact"])
  func aClaudeThatEndsBeforeTakingTheLaunchPromptNeedsYou(_ prompt: String) throws {
    let sbd = try Instance()
    sbd.hold("hold-start")
    let s = try sbd.new(prompt: prompt, name: "killed")
    let pid = try #require(try sbd.waitFor(s.id, "claude to run") { $0.claudePid != nil }.claudePid)
    try #require(try sbd.get(s.id).state == .working)

    kill(pid_t(pid), SIGTERM)

    try sbd.waitFor(s.id, "the session to need you") { $0.state == .needsYou }
    try sbd.release("hold-start")
  }

  /// Claude stops before its SessionStart at a dialog that sbd has no reader for (#954).
  @Test func aClaudeAtAnUnknownStartupDialogNeedsYouUntilTheDialogIsAnswered() throws {
    let sbd = try Instance()
    sbd.hold("ask-startup-unknown")
    let s = try sbd.new(prompt: "hello", name: "unknown")
    try sbd.waitFor("the unknown dialog", timeout: 30) { try sbd.screen(s.id).contains("Try the new renderer?") }
    let pid = try sbd.waitForClaudePid(s.id)
    #expect(try sbd.get(s.id).state == .working)

    // Each request runs a tick. The first starts the count at the latest.
    try sbd.passUnreportedFallback(s.id, after: 0)
    try sbd.advanceClock(31_000)
    let waiting = try sbd.waitFor(s.id, "the unknown dialog to need the user") { $0.claudeBlocked == true }
    #expect(waiting.state == .needsYou)
    #expect(waiting.reason.contains("terminal"))
    #expect(waiting.triage?.source == .rule)
    #expect(waiting.cards.isEmpty)
    #expect(try sbd.triage().map(\.id).contains(s.id))

    for _ in 0..<2 { try sbd.advanceClock(Int64(sbd.idleStopSeconds + 1) * 1000) }
    usleep(1_000_000)
    let idle = try sbd.get(s.id)
    #expect(idle.live)
    #expect(idle.claudePid == pid)
    #expect(idle.claudeBlocked == true)
    #expect(try sbd.events(s.id, kind: "stopped").isEmpty)

    try sbd.press(s.id, "Enter")
    let answered = try sbd.waitFor(s.id, "the launch prompt's reply") { $0.lastReply == "Done: hello" }
    #expect(answered.claudeBlocked != true)
    // A second delivery would come with a later tick. Each request runs one.
    for _ in 0..<3 { try sbd.advanceClock(5_000) }
    usleep(500_000)
    #expect(try sbd.events(s.id, kind: "UserPromptSubmit").compactMap { $0.data["prompt"]?.string } == ["hello"])
    #expect(try sbd.events(s.id, kind: "startup_screen").map { $0.data["known"]?.bool } == [false])
    #expect(try sbd.get(s.id).claudeBlocked != true)
  }
}
