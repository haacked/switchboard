import Foundation
import SwitchboardCore
import Testing

/// `sb profile` and the `profile` op read config.json's `profile`, and the app's `profile` op sets it. A set changes
/// only the fields it names and keeps every other key of config.json. Every session that claude starts after a set,
/// without an sbd restart, ends its `--append-system-prompt` with the profile's block. The profile goes nowhere else.
/// `CallerCheckTests` covers who may set it.
@Suite(.blocking(timeLimit: .seconds(120))) struct ProfileTests {
  static let fields: [String: JSON] = [
    "name": "Robin Kim", "pronouns": "they/them", "role": "Staff engineer", "timeZone": "America/Los_Angeles",
    "notes": "Short PRs.\nAsk before deleting branches.",
  ]

  let conversations = ManagerConversationsTests()
  let groupPrompts = GroupContextPromptTests()

  /// The profile that config.json's `profile` holding `fields` decodes to.
  static func profile(_ fields: [String: JSON]) throws -> UserProfile {
    try JSONCoding.convert(JSON.object(fields), to: UserProfile.self)
  }

  /// The block that sbd builds from config.json's `profile` holding `fields`.
  static func block(_ fields: [String: JSON]) throws -> String { try #require(try profile(fields).promptBlock) }

  /// The values of every `--append-system-prompt` of the session's latest launch, joined.
  func appended(_ sbd: Instance, _ id: String) throws -> String { try groupPrompts.appended(sbd, id) }

  /// What `sb profile --json` prints.
  func shown(_ sbd: Instance) throws -> UserProfile {
    try decode(UserProfile.self, try sbd.sb("profile", "--json"))
  }

  func profileKey(_ sbd: Instance) throws -> JSON? { try sbd.config()["profile"] }

  /// Sets the fields as the app's You panel does. `sbd` must be an instance made with `besideApp: true`.
  @discardableResult
  func set(_ sbd: Instance, _ fields: [String: JSON] = fields) throws -> JSON {
    try sbd.appCall("profile", ["profile": .object(fields)])
  }

  // MARK: Setting

  @Test func aSetWritesTheProfileToConfigAndKeepsTheOtherKeys() throws {
    let sbd = try Instance(besideApp: true)
    var before = try sbd.config()

    try set(sbd)

    var after = try sbd.config()
    #expect(after["profile"] == .object(Self.fields))
    before["profile"] = nil
    after["profile"] = nil
    #expect(after == before)
  }

  @Test func aSecondSetChangesOnlyTheFieldsItNames() throws {
    let sbd = try Instance(besideApp: true)

    try set(sbd, ["name": "Robin Kim"])
    try set(sbd, ["role": "Staff engineer"])

    #expect(try profileKey(sbd) == ["name": "Robin Kim", "role": "Staff engineer"])
  }

  @Test func aSetAnswersTheProfile() throws {
    let sbd = try Instance(besideApp: true)

    let answer = try JSONCoding.convert(try set(sbd), to: UserProfile.self)

    #expect(answer == (try Self.profile(Self.fields)))
  }

  @Test func aReadPrintsTheProfileAndChangesNothing() throws {
    let sbd = try Instance(besideApp: true)
    try set(sbd)
    let before = try configText(sbd)

    let profile = try shown(sbd)

    #expect(profile == (try Self.profile(Self.fields)))
    #expect(try configText(sbd) == before)
  }

  @Test func aReadOfNoProfilePrintsAnEmptyOne() throws {
    let sbd = try Instance()

    #expect(try shown(sbd) == UserProfile())
    #expect(try sbd.run(["profile"]).status == 0)
  }

  @Test func aReadFromInsideAnAgentIsAllowed() throws {
    let sbd = try Instance(besideApp: true)
    try set(sbd)

    let r = try sbd.run(["profile", "--json"], env: ["CLAUDECODE": "1"])

    #expect(r.status == 0, "\(text(r))")
  }

  // MARK: The launch prompt

  @Test func aSessionAfterASetLaunchesWithTheBlockWithoutARestart() throws {
    let sbd = try Instance(besideApp: true)
    try set(sbd)

    let s = try sbd.idleSession()

    let prompt = try appended(sbd, s.id)
    #expect(prompt.contains(try Self.block(Self.fields)), "\(prompt)")
  }

  /// sbd reads config.json again when its modification time changes, so a hand edit reaches the next launch.
  @Test func aHandEditOfConfigReachesTheNextLaunch() throws {
    let sbd = try Instance()
    try sbd.set("profile", to: .object(Self.fields))

    let s = try sbd.idleSession()

    let prompt = try appended(sbd, s.id)
    #expect(prompt.contains(try Self.block(Self.fields)), "\(prompt)")
  }

  @Test func aSessionWithAnEmptyProfileLaunchesWithoutABlock() throws {
    let sbd = try Instance()

    let s = try sbd.idleSession()

    let prompt = try appended(sbd, s.id)
    #expect(!prompt.contains("About the user"), "\(prompt)")
  }

  @Test func aManagerConversationLaunchesWithTheBlockToo() throws {
    let sbd = try Instance()
    try sbd.set("profile", to: .object(Self.fields))

    let c = try idleConversation(sbd)

    let prompt = try appended(sbd, c.id)
    #expect(prompt.contains(try Self.block(Self.fields)), "\(prompt)")
  }

  /// claude.sh passes the prompt through `shellQuote`. Notes that hold shell syntax must reach claude as one
  /// argument, byte for byte, and must never run.
  @Test func notesWithShellSyntaxArriveUnchangedAndNeverRun() throws {
    let sbd = try Instance(besideApp: true)
    let substituted = "\(sbd.home.path)/ran-substitution"
    let backticked = "\(sbd.home.path)/ran-backticks"
    let notes =
      "it's \"quoted\" $(touch \(substituted)) `touch \(backticked)` $HOME \\n back\\slash\nsecond line; exit 1\n'single' \"double\""

    try set(sbd, ["notes": .string(notes)])
    let s = try sbd.idleSession()

    #expect(try profileKey(sbd)?["notes"]?.string == notes)
    let block = try Self.block(["notes": .string(notes)])
    let values = try OperatorTests().appendedPrompts(sbd, s.id)
    #expect(values.contains { $0.contains(block) }, "\(values)")
    let launch = try #require(conversations.launches(sbd, s).last)
    #expect(launch.contains(block), "\(launch)")
    #expect(!FileManager.default.fileExists(atPath: substituted))
    #expect(!FileManager.default.fileExists(atPath: backticked))
  }

  // MARK: Privacy

  /// The profile goes to config.json and the launch prompt, and never to sbd.log or a GitHub request.
  @Test func theProfileReachesNeitherSbdsLogNorGitHub() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github, besideApp: true)
    let marker = "profile-marker-\(UUID().uuidString)"
    try set(sbd, ["name": .string(marker), "notes": .string("Notes \(marker)")])

    _ = try sbd.idleSession()
    _ = try sbd.client.call("stats", ["timeZone": "America/Los_Angeles", "firstWeekday": 1])
    try sbd.poll(all: true)

    let log = try String(contentsOfFile: sbd.home.log, encoding: .utf8)
    #expect(!log.contains(marker))
    for request in github.requests {
      #expect(!request.query.contains(marker), "\(request.kind)")
      #expect(!JSON.object(request.variables).text.contains(marker), "\(request.kind)")
    }
    for request in github.restRequests {
      #expect(!request.body.contains(marker), "\(request.path)")
      #expect(!request.path.contains(marker), "\(request.path)")
    }
  }
}
