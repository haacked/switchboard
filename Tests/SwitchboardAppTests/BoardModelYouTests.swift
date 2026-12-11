import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// The You panel's model: it reads the stats in the Mac's calendar, and reads and saves the profile through sbd.
@MainActor
@Suite struct BoardModelYouTests {
  @Test func requestArgsCarryTheCalendarsZoneAndFirstWeekday() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
    calendar.firstWeekday = 2

    let args = StatsBuckets.requestArgs(calendar: calendar, refresh: true)

    #expect(args["timeZone"] == "Europe/Berlin")
    #expect(args["firstWeekday"]?.int == 2)
    #expect(args["refresh"] == true)
  }

  @Test func loadStatsKeepsSbdsAnswer() async throws {
    let (model, sent) = recordingModel()
    let stats = UserStats(
      since: 5, periods: ["day": [StatsBucket(start: 0, end: 1, sessions: 2, merged: 3, reviewed: 4)]],
      githubError: nil)
    let answer = try JSON(encoding: stats)
    model.send = { op, args in
      sent.append(op, args)
      return op == "stats" ? answer : .null
    }

    model.loadStats()
    await settle { model.you.stats != nil && !model.you.statsLoading }

    #expect(model.you.stats == stats)
    #expect(model.you.statsError == nil)
    #expect(sent.value.first { $0.op == "stats" }?.args["refresh"] == false)
  }

  @Test func aRefusedStatsReadShowsTheError() async {
    let (model, _) = recordingModel { op, _ in op == "stats" ? "sbd is busy" : nil }

    model.loadStats()
    await settle { model.you.statsError != nil && !model.you.statsLoading }

    #expect(model.you.statsError == "sbd is busy")
    #expect(model.you.stats == nil)
  }

  @Test func loadProfileKeepsSbdsAnswer() async throws {
    let (model, sent) = recordingModel()
    let profile = UserProfile(name: "Sam", pronouns: "they/them")
    let answer = try JSON(encoding: profile)
    model.send = { op, args in
      sent.append(op, args)
      return op == "profile" ? answer : .null
    }

    model.loadProfile()
    await settle { model.you.profile != nil }

    #expect(model.you.profile == profile)
    #expect(model.you.profileError == nil)
    #expect(sent.value.first { $0.op == "profile" }?.args["profile"] == nil)
  }

  @Test func saveProfileSendsEveryFieldSoAnEmptyOneClears() async {
    let (model, sent) = recordingModel()

    model.saveProfile(UserProfile(name: "Sam", pronouns: "they/them"))
    await sent.wait(for: "profile")

    let fields = sent.value.first { $0.op == "profile" }?.args["profile"]
    #expect(fields == ["name": "Sam", "pronouns": "they/them", "role": "", "timeZone": "", "notes": ""])
  }

  @Test func aRefusedSaveShowsTheErrorInThePanel() async {
    let (model, _) = recordingModel { op, _ in op == "profile" ? "only you can change your profile" : nil }

    model.saveProfile(UserProfile(name: "Sam"))
    await settle { model.you.profileError != nil }

    #expect(model.you.profileError == "only you can change your profile")
    #expect(model.actionError == nil)
  }

  @Test(arguments: [(0, "No streak yet"), (1, "1 day streak"), (5, "5 day streak"), (14, "14+ day streak")])
  func streakText(days: Int, text: String) {
    #expect(YouStats.streakText(days, window: 14) == text)
  }
}
