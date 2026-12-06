import Foundation
import SwitchboardCore
import Testing

/// A project chat's CLAUDE.md and the notices that a running chat hears carry only the description that the chat
/// guide trusts. sbd rewrites the guide and tells the chat when the trusted description changes, not when the raw
/// text changes. So a description that Claude wrote, or one that waits for approval, never reaches the chat, and the
/// user's approval of it in the app puts it in the guide and sends one notice. Each sbd runs beside the app, so a
/// write by the user goes through `appCall`.
@Suite(.blocking(timeLimit: .seconds(120))) struct ChatGuideTrustTests {
  let described = GroupDescriptionTests()
  let shared = GroupTests()

  static let claudeText = "Claude's text."
  static let userText = "The user's text."
  /// The notice that the project no longer has a description that the user wrote or approved.
  static let noDescription = "Switchboard: this project no longer has a description that the user wrote or approved."
  /// A phrase of each notice about the description: the user changed it, or the project no longer has one that the
  /// user wrote or approved.
  static let noticeMarks = ["this project's description", "a description that the user wrote or approved"]

  /// Adds the project from the app when the user wrote the description, and as Claude from the test process
  /// otherwise.
  @discardableResult
  func add(_ sbd: Instance, _ name: String, description: String, by author: Author) throws -> GroupSummary {
    if author == .you { return try sbd.appAddGroup(name, description: description) }
    return try sbd.client.call(
      "group-add", ["name": .string(name), "description": .string(description), "by": .string(author.rawValue)],
      as: GroupSummary.self)
  }

  /// Saves the description from the app when the user wrote it, and as Claude from the test process otherwise.
  @discardableResult
  func describe(_ sbd: Instance, _ group: String, _ text: String, by author: Author) throws -> GroupSummary {
    if author == .you { return try sbd.appDescribe(group, text) }
    return try sbd.client.call(
      "group-describe", ["group": .string(group), "text": .string(text), "by": .string(author.rawValue)],
      as: GroupSummary.self)
  }

  func guide(_ chat: SessionSummary) throws -> String {
    try String(contentsOfFile: "\(chat.cwd)/CLAUDE.md", encoding: .utf8)
  }

  /// The messages sent to the chat that tell it about the project's description.
  func descriptionNotices(_ sbd: Instance, _ chat: SessionSummary) throws -> [String] {
    try sent(sbd, chat.id).filter { text in Self.noticeMarks.contains { text.contains($0) } }
  }

  // MARK: A Claude description stays out

  /// The two requests that store a description that Claude wrote.
  enum ClaudeWrite: String, CaseIterable, CustomTestStringConvertible {
    case add, describe
    var testDescription: String { rawValue }
  }

  @Test(arguments: ClaudeWrite.allCases)
  func aNewChatOfAProjectWithAClaudeDescriptionGetsTheGuideAlone(_ write: ClaudeWrite) throws {
    let sbd = try Instance(besideApp: true)
    switch write {
    case .add: try add(sbd, "Flags", description: Self.claudeText, by: .claude)
    case .describe:
      _ = try addGroup(sbd, "Flags")
      try describe(sbd, "Flags", Self.claudeText, by: .claude)
    }

    let c = try chat(sbd, "Flags")

    #expect(try guide(c) == Chat.guide)
  }

  @Test func aClaudeDescribeOfAProjectWithoutADescriptionTellsTheChatNothing() throws {
    let sbd = try Instance(besideApp: true)
    _ = try addGroup(sbd, "Flags")
    let c = try described.liveChat(sbd, "Flags")

    try describe(sbd, "Flags", Self.claudeText, by: .claude)

    let notices = try descriptionNotices(sbd, c)
    #expect(notices.isEmpty, "\(notices)")
    #expect(try guide(c) == Chat.guide)
  }

  @Test func aClaudeDescribeOverTheUsersDescriptionKeepsClaudesTextOutOfTheChat() throws {
    let sbd = try Instance(besideApp: true)
    try add(sbd, "Flags", description: Self.userText, by: .you)
    let c = try described.liveChat(sbd, "Flags")

    try describe(sbd, "Flags", Self.claudeText, by: .claude)

    let text = try guide(c)
    #expect(!text.contains(Self.claudeText), "\(text)")
    let texts = try sent(sbd, c.id)
    #expect(!texts.contains { $0.contains(Self.claudeText) }, "\(texts)")
    let untrusted = SessionGroup(
      id: "g", name: "Flags", description: Self.claudeText, descriptionBy: .claude, created: 0)
    let notices = try descriptionNotices(sbd, c)
    #expect(notices == [Chat.describedNotice(group: untrusted)], "\(notices)")
  }

  /// Claude's rewrite of the user's text keeps the text and makes Claude its author, so the guide no longer trusts it.
  @Test func aClaudeRewriteOfTheSameTextTakesItOutOfTheChatGuide() throws {
    let sbd = try Instance(besideApp: true)
    try add(sbd, "Flags", description: Self.userText, by: .you)
    let c = try described.liveChat(sbd, "Flags")
    try #require(try guide(c).contains(Self.userText))

    try describe(sbd, "Flags", Self.userText, by: .claude)

    #expect(try guide(c) == Chat.guide)
  }

  @Test func sbdLeavesAClaudeDescriptionOutOfTheChatGuideAtEachStart() throws {
    let sbd = try Instance(besideApp: true)
    try add(sbd, "Flags", description: Self.claudeText, by: .claude)
    let c = try chat(sbd, "Flags")
    try "stale \(Self.claudeText)".write(toFile: "\(c.cwd)/CLAUDE.md", atomically: true, encoding: .utf8)

    try sbd.restart(setting: "tickSeconds", to: 0.2)

    #expect(try guide(c) == Chat.guide)
  }

  /// `sb manager end --new` on a project chat writes the guide for the chat that it starts in its place.
  @Test func aChatStartedInPlaceOfAnEndedOneLeavesAClaudeDescriptionOut() throws {
    let sbd = try Instance(besideApp: true)
    try add(sbd, "Flags", description: Self.claudeText, by: .claude)
    let c = try described.liveChat(sbd, "Flags")
    try "stale \(Self.claudeText)".write(toFile: "\(c.cwd)/CLAUDE.md", atomically: true, encoding: .utf8)

    let answer = try #require(JSON.parse(try sbd.sb("manager", "end", c.id, "--new", "--json")))
    try #require(answer["started"]?["id"]?.string != nil, "\(answer.text)")

    #expect(try guide(c) == Chat.guide)
  }

  /// A merge of two projects without a description writes "Merged from" as Claude's, so it stays out of the
  /// survivor's chat.
  @Test func aMergeDescriptionStaysOutOfTheSurvivorsChat() throws {
    let l = try shared.linkedGroups(besideApp: true)
    let c = try described.liveChat(l.sbd, "Flags")

    _ = try shared.accept(l.sbd, shared.mergeId(l.flags, l.docs))

    let survivor = try described.listed(l.sbd, l.flags.id)
    let merged = try #require(survivor.description)
    try #require(survivor.descriptionBy == .claude)
    #expect(try guide(c) == Chat.guide)
    let texts = try sent(l.sbd, c.id)
    #expect(!texts.contains { $0.contains(merged) }, "\(texts)")
  }

  // MARK: Approving a Claude description

  @Test func approvingAClaudeDescriptionPutsItInTheChatGuide() throws {
    let sbd = try Instance(besideApp: true)
    let g = try add(sbd, "Flags", description: Self.claudeText, by: .claude)
    let c = try described.liveChat(sbd, "Flags")
    try #require(try !guide(c).contains(Self.claudeText))

    try sbd.appApproveDescription(g.id, Self.claudeText)

    let text = try guide(c)
    #expect(text.hasPrefix(Chat.guide))
    #expect(text.hasSuffix("> \(Self.claudeText)"), "\(text)")
  }

  @Test func approvingAClaudeDescriptionTellsTheChatOnce() throws {
    let sbd = try Instance(besideApp: true)
    let g = try add(sbd, "Flags", description: Self.claudeText, by: .claude)
    let c = try described.liveChat(sbd, "Flags")

    try sbd.appApproveDescription(g.id, Self.claudeText)

    let notices = try descriptionNotices(sbd, c)
    #expect(notices.count == 1, "\(notices)")
    #expect(notices.first?.contains(Self.claudeText) == true, "\(notices)")
  }

  @Test func approvingTheSameDescriptionAgainSendsNoSecondNotice() throws {
    let sbd = try Instance(besideApp: true)
    let g = try add(sbd, "Flags", description: Self.claudeText, by: .claude)
    let c = try described.liveChat(sbd, "Flags")

    try sbd.appApproveDescription(g.id, Self.claudeText)
    try sbd.appApproveDescription(g.id, Self.claudeText)

    let notices = try descriptionNotices(sbd, c)
    #expect(notices.count == 1, "\(notices)")
  }

  // MARK: A description that waits for approval

  /// `sb project describe` from a terminal stores a description that waits for approval, so the chat hears nothing.
  @Test func aTerminalDescribeStaysOutOfTheChat() throws {
    let sbd = try Instance(besideApp: true)
    _ = try addGroup(sbd, "Flags")
    let c = try described.liveChat(sbd, "Flags")

    try sbd.sb("group", "describe", "Flags", Self.userText)

    #expect(try guide(c) == Chat.guide)
    let notices = try descriptionNotices(sbd, c)
    #expect(notices.isEmpty, "\(notices)")
  }

  @Test func approvingATerminalDescriptionInTheAppPutsItInTheChatGuideAndTellsTheChatOnce() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    try sbd.sb("group", "describe", "Flags", Self.userText)
    let c = try described.liveChat(sbd, "Flags")
    try #require(try guide(c) == Chat.guide)

    try sbd.appApproveDescription(g.id, Self.userText)

    let text = try guide(c)
    #expect(text.hasSuffix("> \(Self.userText)"), "\(text)")
    let notices = try descriptionNotices(sbd, c)
    #expect(notices.count == 1, "\(notices)")
  }

  // MARK: Clears

  /// Claude takes the user's description away. The chat hears that the project no longer has a trusted description.
  @Test func aClaudeClearOfTheUsersDescriptionSaysTheProjectNoLongerHasOne() throws {
    let sbd = try Instance(besideApp: true)
    let g = try add(sbd, "Flags", description: Self.userText, by: .you)
    let c = try described.liveChat(sbd, "Flags")
    try #require(try guide(c).contains(Self.userText))

    _ = try sbd.client.call("group-describe", ["group": .string(g.id), "clear": true, "by": "claude"])

    #expect(try guide(c) == Chat.guide)
    let notices = try descriptionNotices(sbd, c)
    #expect(notices == [Self.noDescription], "\(notices)")
  }

  /// The same clear from inside a session, as Claude runs it.
  @Test func aClearInsideClaudeOfTheUsersDescriptionSaysTheProjectNoLongerHasOne() throws {
    let sbd = try Instance(besideApp: true)
    _ = try add(sbd, "Flags", description: Self.userText, by: .you)
    let c = try described.liveChat(sbd, "Flags")
    let writer = try sbd.new(name: "writer")

    try sbd.sb(["group", "describe", "Flags", "--clear"], env: inside(writer.id))

    let notices = try descriptionNotices(sbd, c)
    #expect(notices == [Self.noDescription], "\(notices)")
  }

  /// The user's own clear from a terminal is allowed, and the chat hears the same line as for Claude's clear.
  @Test func aTerminalClearOfTheUsersDescriptionSaysTheProjectNoLongerHasOne() throws {
    let sbd = try Instance(besideApp: true)
    _ = try add(sbd, "Flags", description: Self.userText, by: .you)
    let c = try described.liveChat(sbd, "Flags")

    try sbd.sb("group", "describe", "Flags", "--clear")

    #expect(try guide(c) == Chat.guide)
    let notices = try descriptionNotices(sbd, c)
    #expect(notices == [Self.noDescription], "\(notices)")
  }

  /// A clear of a description that waits for approval changes nothing that the chat trusts.
  @Test func aClearOfADescriptionThatWaitsForApprovalTellsTheChatNothing() throws {
    let sbd = try Instance(besideApp: true)
    _ = try addGroup(sbd, "Flags")
    try sbd.sb("group", "describe", "Flags", Self.userText)
    let c = try described.liveChat(sbd, "Flags")

    try sbd.sb("group", "describe", "Flags", "--clear")

    let notices = try descriptionNotices(sbd, c)
    #expect(notices.isEmpty, "\(notices)")
  }
}
