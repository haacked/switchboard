import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// The `profile` request's checks, and `stats` without a GitHub poller. The service never loads, so it starts no
/// tmux server and no claude.
@Suite struct ProfileRequestTests {
  private func call(_ service: Service, _ op: String, _ args: JSON = [:]) -> Response {
    service.handleOnLargeStack(Request(op: op, args: args))
  }

  private func configText(_ home: Home) -> String? { try? String(contentsOfFile: home.config, encoding: .utf8) }

  @Test(arguments: [
    ["insideClaude": true] as JSON, ["caller": "swb_aaaaa"], ["by": "claude"],
  ])
  func aWriteThatTheUserDidNotSendIsRefused(_ who: JSON) throws {
    try withService { service, home in
      var args = who.object ?? [:]
      args["profile"] = ["name": "Mallory"]
      let before = try #require(configText(home))

      let r = call(service, "profile", .object(args))

      #expect(!r.ok)
      #expect(r.error?.contains("only you can change your profile") == true)
      #expect(configText(home) == before)
    }
  }

  @Test func aReadNeedsNoUser() throws {
    try withService { service, _ in
      let r = call(service, "profile", ["insideClaude": true])

      #expect(r.ok)
      #expect(r.result == [:])
    }
  }

  @Test func aWriteMergesFieldsAndAnEmptyOneClears() throws {
    // The first setting that a new install saves has no config.json to read.
    let home = Home(path: try makeShortTempFolder())
    defer { try? FileManager.default.removeItem(atPath: home.path) }
    let service = try Service(home: home, sbPath: "/usr/bin/true")
    #expect(call(service, "profile", ["profile": ["name": "Sam", "role": "engineer"]]).ok)
    let r = call(service, "profile", ["profile": ["role": "", "pronouns": "they/them"]])

    #expect(r.result == ["name": "Sam", "pronouns": "they/them"])
    #expect(service.profile == UserProfile(name: "Sam", pronouns: "they/them"))
  }

  @Test(arguments: [
    ["name": 5] as JSON, ["nickname": "Sam"], ["notes": ["a"]], "Sam",
  ])
  func aFieldThatIsNotKnownTextIsRefused(_ profile: JSON) throws {
    try withService { service, _ in
      let r = call(service, "profile", ["profile": profile])

      #expect(!r.ok)
      #expect(r.error?.contains("are text") == true)
    }
  }

  @Test func anUnknownTimeZoneIsRefused() throws {
    try withService { service, _ in
      let r = call(service, "profile", ["profile": ["timeZone": "Mars/Olympus"]])

      #expect(!r.ok)
      #expect(r.error?.contains("isn't a time zone identifier") == true)
    }
  }

  @Test func statsWithoutAPollerCountSessionsAndSayWhy() throws {
    try withService { service, _ in
      try service.store.recordSessionStart(id: "swb_aaaaa", t: nowMs(), kind: .work)

      let r = call(service, "stats", ["timeZone": "America/Los_Angeles", "firstWeekday": 1])
      let stats = try JSONCoding.convert(try #require(r.result), to: UserStats.self)

      #expect(stats[.day].last?.sessions == 1)
      #expect(stats[.day].last?.merged == nil)
      #expect(stats.githubError?.contains("GitHub polling is off") == true)
    }
  }
}
