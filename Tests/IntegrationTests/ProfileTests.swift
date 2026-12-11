import Foundation
import SwitchboardCore
import Testing

/// `sb profile` and the `profile` op read and set config.json's `profile`. A set changes only the fields it names,
/// keeps every other key of config.json, and needs the user. Every session that claude starts after a set, without an
/// sbd restart, ends its `--append-system-prompt` with the profile's block. The profile goes nowhere else.
@Suite(.blocking(timeLimit: .seconds(120))) struct ProfileTests {
  static let fields: [String: JSON] = [
    "name": "Robin Kim", "pronouns": "they/them", "role": "Staff engineer", "timeZone": "America/Los_Angeles",
    "notes": "Short PRs.\nAsk before deleting branches.",
  ]

  static let setArgs = [
    "profile", "set", "--name", "Robin Kim", "--pronouns", "they/them", "--role", "Staff engineer", "--time-zone",
    "America/Los_Angeles", "--notes", "Short PRs.\nAsk before deleting branches.",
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

  // MARK: Setting

  @Test func aSetWritesTheProfileToConfigAndKeepsTheOtherKeys() throws {
    let sbd = try Instance()
    var before = try sbd.config()

    try sbd.sb(Self.setArgs)

    var after = try sbd.config()
    #expect(after["profile"] == .object(Self.fields))
    before["profile"] = nil
    after["profile"] = nil
    #expect(after == before)
  }

  @Test func aSecondSetChangesOnlyTheFieldsItNames() throws {
    let sbd = try Instance()

    try sbd.sb("profile", "set", "--name", "Robin Kim")
    try sbd.sb("profile", "set", "--role", "Staff engineer")

    #expect(try profileKey(sbd) == ["name": "Robin Kim", "role": "Staff engineer"])
  }

  @Test func aSetPrintsTheProfileWithJSON() throws {
    let sbd = try Instance()

    let printed = try decode(UserProfile.self, try sbd.sb(Self.setArgs + ["--json"]))

    #expect(printed == (try Self.profile(Self.fields)))
  }

  @Test func aReadPrintsTheProfileAndChangesNothing() throws {
    let sbd = try Instance()
    try sbd.sb(Self.setArgs)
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

  /// A session could otherwise rewrite the profile after reading text that an attacker put in its context.
  @Test(arguments: ["Claude Code", "a session", "Codex"])
  func aSetFromInsideAnAgentIsRefused(_ caller: String) throws {
    let sbd = try Instance()
    let env: [String: String]
    switch caller {
    case "a session": env = inside(try sbd.new(name: "writer").id)
    case "Codex": env = ["CODEX_THREAD_ID": "019a0000-0000-7000-8000-000000000001"]
    default: env = ["CLAUDECODE": "1"]
    }
    let before = try configText(sbd)

    let r = try sbd.run(["profile", "set", "--name", "Mallory"], env: env)

    #expect(r.status != 0, "\(text(r))")
    #expect(try configText(sbd) == before)
  }

  @Test func aReadFromInsideAnAgentIsAllowed() throws {
    let sbd = try Instance()
    try sbd.sb(Self.setArgs)

    let r = try sbd.run(["profile", "--json"], env: ["CLAUDECODE": "1"])

    #expect(r.status == 0, "\(text(r))")
  }

  // MARK: The launch prompt

  @Test func aSessionAfterASetLaunchesWithTheBlockWithoutARestart() throws {
    let sbd = try Instance()
    try sbd.sb(Self.setArgs)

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
    try sbd.sb(Self.setArgs)

    let c = try idleConversation(sbd)

    let prompt = try appended(sbd, c.id)
    #expect(prompt.contains(try Self.block(Self.fields)), "\(prompt)")
  }

  /// claude.sh passes the prompt through `shellQuote`. Notes that hold shell syntax must reach claude as one
  /// argument, byte for byte, and must never run.
  @Test func notesWithShellSyntaxArriveUnchangedAndNeverRun() throws {
    let sbd = try Instance()
    let substituted = "\(sbd.home.path)/ran-substitution"
    let backticked = "\(sbd.home.path)/ran-backticks"
    let notes =
      "it's \"quoted\" $(touch \(substituted)) `touch \(backticked)` $HOME \\n back\\slash\nsecond line; exit 1\n'single' \"double\""

    try sbd.sb("profile", "set", "--notes", notes)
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
    let sbd = try Instance.withGitHub(github)
    let marker = "profile-marker-\(UUID().uuidString)"
    try sbd.sb("profile", "set", "--name", marker, "--notes", "Notes \(marker)")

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
