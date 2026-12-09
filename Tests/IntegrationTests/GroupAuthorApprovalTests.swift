import Foundation
import SwitchboardCore
import Testing

/// A write from a session's pane that escapes the pane's process tree is an unverified Claude write. A backgrounded
/// subshell reparents to launchd, so sbd can't tell it from a terminal. sbd stores its description as Claude's, with
/// `descriptionApproved: false`. That description stays out of every session prompt, every fingerprint, and the
/// project chat's guide. In a default `Instance`, `sb` is the app's executable too, so these tests need `besideApp`.
extension GroupAuthorCallerTests {
  static let escaped = "Escaped the pane check."

  /// Runs `( sleep 1; env -u CLAUDECODE sb project describe Flags <escaped> & )` as a tool call of `owner`'s claude,
  /// and waits until sbd stores the description. The subshell exits at once, so launchd adopts the backgrounded sb
  /// before it connects.
  func describeFromABackgroundedSubshell(_ sbd: Instance, of owner: SessionSummary, _ group: String) throws {
    let sb = shellQuote("\(Instance.bin)/sb")
    try sbd.writeScript(
      "escape", "( sleep 1; env -u CLAUDECODE \(sb) project describe Flags \(shellQuote(Self.escaped)) & )")
    let r = try panes.runInPane(sbd, of: owner, "escape")
    try #require(r.status == 0, "\(r.stderr)")
    let described = try sbd.waitFor("the escaped description", fetch: { try self.group(sbd, group) }) {
      $0.description == Self.escaped
    }
    try #require(described.descriptionBy == .claude, "sbd took the backgrounded write as the user's")
  }

  @Test func aBackgroundedDescribeFromAClaudePaneIsClaudesAndWaitsForApproval() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let worker = try sbd.idleSession(name: "worker")

    try describeFromABackgroundedSubshell(sbd, of: worker, g.id)

    #expect(try sbd.descriptionApproved(g.id) == false)
  }

  @Test func aBackgroundedDescribeFromAClaudePaneStaysOutOfAWorkSessionsPrompt() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let worker = try sbd.idleSession(name: "worker")
    try describeFromABackgroundedSubshell(sbd, of: worker, g.id)

    let s = try member(sbd, g, name: "member")

    let all = try GroupContextPromptTests().args(sbd, s.id)
    #expect(!all.contains { $0.contains(Self.escaped) }, "\(all)")
  }

  /// The fingerprint leaves the waiting description out, so a running member hears no notice.
  @Test func aBackgroundedDescribeFromAClaudePaneIsNotHeardByARunningMember() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let worker = try sbd.idleSession(name: "worker")
    let notices = GroupContextNoticeTests()
    let s = try member(sbd, g, name: "member")
    let before = contexts(sbd, s).count

    try describeFromABackgroundedSubshell(sbd, of: worker, g.id)
    try notices.prompt(sbd, s, "next")

    #expect(notices.notices(sbd, s, g, after: before).isEmpty, "\(contexts(sbd, s))")
  }

  @Test func aBackgroundedDescribeFromAClaudePaneStaysOutOfTheChatGuide() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let worker = try sbd.idleSession(name: "worker")
    let c = try GroupDescriptionTests().liveChat(sbd, "Flags")

    try describeFromABackgroundedSubshell(sbd, of: worker, g.id)

    #expect(try String(contentsOfFile: "\(c.cwd)/CLAUDE.md", encoding: .utf8) == Chat.guide)
    let texts = try sent(sbd, c.id)
    #expect(!texts.contains { $0.contains(Self.escaped) }, "\(texts)")
  }

  /// A new chat writes its guide from the stored project, so the waiting description stays out of it too.
  @Test func aChatStartedAfterABackgroundedDescribeGetsTheGuideAlone() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let worker = try sbd.idleSession(name: "worker")
    try describeFromABackgroundedSubshell(sbd, of: worker, g.id)

    let c = try chat(sbd, "Flags")

    #expect(try String(contentsOfFile: "\(c.cwd)/CLAUDE.md", encoding: .utf8) == Chat.guide)
  }
}
