import Foundation
import Testing

@testable import SwitchboardCore

private func config(_ text: String) throws -> Config { try JSONCoding.decode(Config.self, from: text) }

/// The Operator chat's kind, its config.json section, its model at launch, and the names that the prompts render.
@Suite struct OperatorChatTests {
  // MARK: config.json's operatorChat

  @Test(arguments: ["{}", #"{"operatorChat": {}}"#, #"{"operatorChat": null}"#, #"{"operatorChat": {"future": 1}}"#])
  func withoutValuesTheChatRunsSonnet(_ text: String) throws {
    #expect(try config(text).operatorChat.model == "sonnet")
  }

  @Test(arguments: ["{}", #"{"operatorChat": {}}"#, #"{"operatorChat": null}"#, #"{"operatorChat": {"future": 1}}"#])
  func withoutValuesTheChatsWindowIs100k(_ text: String) throws {
    #expect(try config(text).operatorChat.autoCompactWindow == 100_000)
  }

  /// The chat's defaults are its own. The Manager's and the operator's settings don't reach it.
  @Test func theManagerAndOperatorSettingsLeaveTheChatsDefaults() throws {
    let c = try config(
      #"{"model": "haiku", "manager": {"model": "opus", "autoCompactWindow": 250000}, "operator": {"model": "haiku", "autoCompactWindow": 150000}}"#
    )

    #expect(c.operatorChat == OperatorChatSettings())
  }

  @Test(arguments: ["haiku", "opus", "claude-opus-5-5", "opus[1m]"])
  func configReadsTheChatsModel(_ model: String) throws {
    #expect(try config(#"{"operatorChat": {"model": "\#(model)"}}"#).operatorChat.model == model)
  }

  @Test(arguments: [250_000, 0])
  func configReadsTheChatsWindow(_ window: Int) throws {
    #expect(
      try config(#"{"operatorChat": {"autoCompactWindow": \#(window)}}"#).operatorChat.autoCompactWindow == window)
  }

  static let badModels = [#""""#, #"" ""#, #""-p""#, #""--model""#, #""a b""#, #"" haiku""#, "5", "true", "[]", "{}"]

  @Test(arguments: badModels)
  func aBadModelKeepsSonnet(_ value: String) throws {
    let c = try config(#"{"operatorChat": {"model": \#(value), "autoCompactWindow": 150000}}"#)

    #expect(c.operatorChat.model == "sonnet")
  }

  @Test(arguments: badModels)
  func aBadModelKeepsTheGoodWindow(_ value: String) throws {
    let c = try config(#"{"operatorChat": {"model": \#(value), "autoCompactWindow": 150000}}"#)

    #expect(c.operatorChat.autoCompactWindow == 150_000)
  }

  static let badWindows = [#""100000""#, "1.5", "true", "[]", "{}", #""big""#]

  @Test(arguments: badWindows)
  func aBadWindowKeeps100k(_ value: String) throws {
    let c = try config(#"{"operatorChat": {"model": "haiku", "autoCompactWindow": \#(value)}}"#)

    #expect(c.operatorChat.autoCompactWindow == 100_000)
  }

  @Test(arguments: badWindows)
  func aBadWindowKeepsTheGoodModel(_ value: String) throws {
    let c = try config(#"{"operatorChat": {"model": "haiku", "autoCompactWindow": \#(value)}}"#)

    #expect(c.operatorChat.model == "haiku")
  }

  /// Throwing would make sbd ignore all of config.json, so a bad field must leave the other sections as they are.
  @Test(arguments: badModels.map { #"{"model": \#($0)}"# } + badWindows.map { #"{"autoCompactWindow": \#($0)}"# })
  func aBadFieldKeepsTheRestOfTheConfig(_ section: String) throws {
    let c = try config(#"{"operatorChat": \#(section), "manager": {"model": "haiku"}, "branchPrefix": "haacked/"}"#)

    #expect(c.manager.model == "haiku")
    #expect(c.branchPrefix == "haacked/")
  }

  @Test(arguments: ["5", #""sonnet""#, "[]", "true"])
  func anOperatorChatThatIsNotAnObjectKeepsTheDefaultsAndTheRestOfTheConfig(_ value: String) throws {
    let c = try config(#"{"operatorChat": \#(value), "branchPrefix": "haacked/"}"#)

    #expect(c.operatorChat == OperatorChatSettings())
    #expect(c.branchPrefix == "haacked/")
  }

  @Test func theSettingsRoundTripThroughConfig() throws {
    var c = Config()
    c.operatorChat.model = "haiku"
    c.operatorChat.autoCompactWindow = 120_000

    let decoded = try JSONCoding.decode(Config.self, from: try JSON(encoding: c).text)

    #expect(decoded.operatorChat == c.operatorChat)
  }

  // MARK: The kind

  @Test(
    arguments: [
      (nil, true, true, nil, SessionKind.operatorChat), (nil, true, nil, nil, .operatorChat),
      (nil, true, true, "g1", .operatorChat), (false, true, true, nil, .operatorChat),
      (true, true, true, nil, .operator), (nil, false, true, nil, .manager), (nil, nil, true, nil, .manager),
      (nil, false, nil, nil, .work),
    ] as [(Bool?, Bool?, Bool?, String?, SessionKind)])
  func aSessionWithOperatorChatSetIsTheChat(
    _ isOperator: Bool?, _ operatorChat: Bool?, _ manager: Bool?, _ chat: String?, _ kind: SessionKind
  ) {
    var s = Session(id: "s1", name: "s", cwd: "/tmp", claudeSessionId: "c1", created: 0)
    s.isOperator = isOperator
    s.operatorChat = operatorChat
    s.manager = manager
    s.chat = chat

    #expect(s.kind == kind)
  }

  @Test func theChatsKindDecodesFromItsName() throws {
    #expect(try JSONCoding.decode([SessionKind].self, from: #"["operator-chat"]"#) == [.operatorChat])
  }

  @Test func aStoredChatKeepsItsKindAfterARoundTrip() throws {
    var s = Session(id: "s1", name: Manager.operatorChatName, cwd: "/tmp", claudeSessionId: "c1", created: 0)
    s.manager = true
    s.operatorChat = true

    let decoded = try JSONCoding.decode(Session.self, from: try JSON(encoding: s).text)

    #expect(decoded.kind == .operatorChat)
  }

  // MARK: A pause from the chat

  static let chatPauser = Pause.Pauser(id: "s1", name: Manager.operatorChatName, kind: .operatorChat)

  /// An sbd from before the chat can't decode its kind. The chat is stored as a Manager conversation for it.
  @Test func theChatAsPauserEncodesAsAManagerConversation() throws {
    #expect(try JSON(encoding: Self.chatPauser)["kind"]?.string == "manager")
  }

  @Test func theChatAsPauserEncodesOperatorChat() throws {
    #expect(try JSON(encoding: Self.chatPauser)["operatorChat"]?.bool == true)
  }

  @Test func theChatAsPauserDecodesBackToTheChat() throws {
    let decoded = try JSONCoding.decode(Pause.Pauser.self, from: try JSON(encoding: Self.chatPauser).text)

    #expect(decoded.kind == .operatorChat)
  }

  @Test func aManagerPauserEncodesNoOperatorChat() throws {
    let pauser = Pause.Pauser(id: "s1", name: "Cache work", kind: .manager)

    #expect(try JSON(encoding: pauser)["operatorChat"] == nil)
  }

  @Test func aStoredManagerPauserWithoutOperatorChatDecodesAsAManagerConversation() throws {
    let stored = #"{"id": "s1", "name": "Cache work", "kind": "manager"}"#

    let decoded = try JSONCoding.decode(Pause.Pauser.self, from: stored)

    #expect(decoded.kind == .manager)
  }

  @Test func theChatsLabelIsTheOperator() {
    #expect(SessionKind.operatorChat.label == "the Operator")
  }

  @Test func theChatRunsInTheManagerFolder() {
    #expect(SessionKind.operatorChat.runsInManagerFolder)
  }

  @Test func theChatsInboxReachIsAConversations() {
    #expect(SessionKind.operatorChat.inboxItems == SessionKind.manager.inboxItems)
  }

  // MARK: The model

  @Test(arguments: [nil, "opus"])
  func theChatRunsTheChatModelWhateverItStores(_ stored: String?) {
    let model = SessionModel.launch(
      kind: .operatorChat, stored: stored, coordinatorModel: "opus", operatorModel: "haiku",
      operatorChatModel: "sonnet")

    #expect(model == "sonnet")
  }

  @Test func theChatStoresNoModelEvenWithAWorkModel() {
    #expect(SessionModel.stored(kind: .operatorChat, requested: nil, workModel: "opus") == nil)
  }

  @Test(arguments: [SessionKind.manager, .chat, .operator, .work])
  func noOtherKindRunsTheChatModel(_ kind: SessionKind) {
    let model = SessionModel.launch(
      kind: kind, stored: nil, coordinatorModel: "opus", operatorModel: "haiku", operatorChatModel: "sonnet")

    #expect(model != "sonnet")
  }

  // MARK: Names and prompts

  @Test(arguments: [Prompt.managerGuide, .operatorRole, .operatorChat])
  func managerOperatorNameRendersFollowThrough(_ prompt: Prompt) {
    #expect(prompt.values["managerOperatorName"] == "Follow-through")
  }

  @Test func theManagerGuideNoLongerHandsWorkWithSbOperator() {
    #expect(!Manager.guide.contains(#"sb operator ""#), "\(Manager.guide)")
  }

  @Test(arguments: ["`sb send Follow-through ", "session `Follow-through`"])
  func theManagerGuideHandsStandingWorkToFollowThrough(_ phrase: String) {
    #expect(Manager.guide.contains(phrase), "\(Manager.guide)")
  }

  @Test(arguments: ["sb send Operator", "session `Operator`", "sb schedule Operator"])
  func theManagerGuideNeverSendsStandingWorkToTheChat(_ phrase: String) {
    #expect(!Manager.guide.contains(phrase), "\(Manager.guide)")
  }

  @Test func theChatsPromptNamesFollowThrough() {
    #expect(Prompts.text(.operatorChat).contains("Follow-through"))
  }

  @Test func theChatsAppendedPromptIsItsRoleThenTheConversationPrompt() throws {
    let prompt = Manager.operatorChatPrompt
    let role = try #require(prompt.range(of: Prompts.text(.operatorChat)))
    let conversation = try #require(prompt.range(of: Manager.conversationPrompt, options: .backwards))

    #expect(role.lowerBound == prompt.startIndex)
    #expect(role.upperBound <= conversation.lowerBound)
  }
}
