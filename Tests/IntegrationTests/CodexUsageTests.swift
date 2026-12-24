import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// `sb usage` for Codex accounts: live limits from `codex app-server`'s
/// `account/rateLimits/read` with no `source`, else limits from the newest
/// rollout with `"source": "rollout"`, "no reading" without either, and
/// sign-in from `codex login status`. Claude readings keep their keys and gain
/// only `agent`.
@Suite(.blocking(timeLimit: .seconds(120))) struct CodexUsageTests {
  /// A sbd with the Claude account A, active and signed in, and the Codex
  /// account `.codex-work`. Its usage reader asks `fake` for A.
  func instance(_ fake: FakeUsage) throws -> Instance {
    let sbd = try Instance(
      accounts: ["A"], codexAccounts: [".codex-work"], inheriting: .unset,
      config: ["usage": ["url": .string(fake.url), "pollSeconds": 0, "keychain": false]])
    try sbd.sb("account", "use", "A")
    try sbd.signIn("A", token: "token-a")
    return sbd
  }

  /// The stub answers `account/rateLimits/read` with an error without stub-rate-limits.json, and the reading records
  /// no error for it.
  @Test func aCodexAccountReportsTheLimitsOfItsNewestRollout() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    try sbd.writeCodexRollout(folder)

    let row = try sbd.row(try sbd.usageRows(), folder)
    let reading = try JSONCoding.convert(row, to: AccountUsage.self)

    #expect(row["agent"]?.string == "codex")
    #expect(!appServerCalls(sbd, folder).isEmpty, "\(sbd.codexCalls())")
    #expect(row["source"]?.string == "rollout")
    #expect(reading.name == "codex-work")
    #expect(reading.limits.map(\.kind) == ["session", "weekly_all"])
    #expect(reading.limits.map(\.percent) == [12.5, 34])
    #expect(reading.limits.map(\.resetsAt) == [1_735_805_045_000, 1_736_305_445_000])
    #expect(reading.error == nil)
    #expect(reading.signedOut != true)
  }

  /// `checked` is the time Codex reported the limits, not the time sbd read the file.
  @Test func aCodexReadingIsCheckedAtTheTimeCodexReportedIt() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    try sbd.writeCodexRollout(folder)

    let reading = try JSONCoding.convert(try sbd.row(try sbd.usageRows(), folder), to: AccountUsage.self)

    #expect(reading.checked == Instance.codexRolloutAt)
  }

  @Test func theTextOutputShowsTheCodexLimits() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    try sbd.writeCodexRollout(sbd.account(".codex-work"))

    let blocks = try sbd.sb("usage").components(separatedBy: "\n\n")

    let block = try #require(blocks.first { $0.contains(sbd.account(".codex-work")) }, "\(blocks)")
    #expect(block.contains("5-hour"), "\(block)")
    #expect(block.contains("Weekly"), "\(block)")
    #expect(block.contains("13%") || block.contains("12%"), "\(block)")
    #expect(block.contains("34%"), "\(block)")
    #expect(block.contains("reported "), "\(block)")
  }

  /// Without a rollout, sbd shows no number. A missing rollout is not a sign-out.
  @Test func aCodexAccountWithoutARolloutSaysNoLimitsSeenYet() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")

    let row = try sbd.row(try sbd.usageRows(), folder)
    let text = try sbd.sb("usage")

    #expect(row["agent"]?.string == "codex")
    #expect(row["limits"]?.array?.isEmpty == true)
    #expect(row["signedOut"]?.bool != true)
    let block = try #require(text.components(separatedBy: "\n\n").first { $0.contains(folder) }, "\(text)")
    #expect(block.contains("no Codex limits seen yet"), "\(block)")
  }

  /// A keyring login leaves no auth.json, so only `codex login status` decides.
  @Test func aCodexAccountWithoutAuthJsonIsSignedInWhenCodexSaysSo() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    try sbd.writeCodexRollout(folder)
    #expect(!FileManager.default.fileExists(atPath: "\(folder)/auth.json"))

    let reading = try JSONCoding.convert(try sbd.row(try sbd.usageRows(), folder), to: AccountUsage.self)

    #expect(reading.signedOut != true)
    #expect(reading.error == nil)
  }

  /// The stub exits 1 for `login status`. An auth.json doesn't overrule it.
  @Test func aCodexAccountThatCodexReportsSignedOutIsSignedOut() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    FileManager.default.createFile(atPath: "\(folder)/auth.json", contents: Data("{}".utf8))
    sbd.signOutOfCodex(folder)

    let reading = try JSONCoding.convert(try sbd.row(try sbd.usageRows(), folder), to: AccountUsage.self)

    #expect(reading.signedOut == true)
    #expect(reading.error?.contains("codex login") == true, "\(reading.error ?? "nil")")
    #expect(reading.error?.contains("/login") == false, "\(reading.error ?? "nil")")
  }

  /// A `codex login status` that never answers costs the read 10 s and records an error, not a sign-out.
  @Test func aCodexLoginStatusThatHangsTimesOutWithAnError() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    FileManager.default.createFile(atPath: "\(folder)/stub-slow", contents: nil)
    let started = Date()

    let reading = try JSONCoding.convert(try sbd.row(try sbd.usageRows(), folder), to: AccountUsage.self)

    #expect(Date().timeIntervalSince(started) < 25)
    #expect(reading.error?.contains("did not answer") == true, "\(reading.error ?? "nil")")
    #expect(reading.signedOut != true)
  }

  @Test func theUsageReadRunsCodexLoginStatusUnderTheAccount() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")

    _ = try sbd.usageRows()

    #expect(sbd.codexCalls().contains { $0.home == folder && $0.args == "login status" }, "\(sbd.codexCalls())")
    let logins = sbd.codexCalls().filter { $0.args.hasPrefix("login") && $0.args != "login status" }
    #expect(logins.isEmpty, "\(logins)")
  }

  /// A Codex account sends no OAuth request and never runs claude, which would
  /// write Claude files into the Codex folder.
  @Test func aCodexReadingUsesNeitherTheOAuthEndpointNorClaude() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    try sbd.writeCodexRollout(folder)
    let before = [folder: sbd.tree(folder)]

    _ = try sbd.usageRows()

    #expect(fake.requests.map(\.authorization) == ["Bearer token-a"])
    sbd.expectClaudeNeverRan(in: [folder], before: before)
  }

  // MARK: Live limits from codex app-server

  /// Expects the limits of the fixture `account/rateLimits/read` result.
  func expectLiveLimits(_ reading: AccountUsage, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(reading.limits.map(\.kind) == ["session", "weekly_all"], sourceLocation: sourceLocation)
    #expect(reading.limits.map(\.label) == ["5-hour", "Weekly"], sourceLocation: sourceLocation)
    #expect(reading.limits.map(\.percent) == [71, 42.5], sourceLocation: sourceLocation)
    #expect(reading.limits.map(\.resetsAt) == [1_797_358_708_000, 1_797_800_000_000], sourceLocation: sourceLocation)
  }

  /// The calls of the codex stub's `app-server` under the folder.
  func appServerCalls(_ sbd: Instance, _ folder: String) -> [Instance.CodexCall] {
    sbd.codexCalls().filter { $0.home == folder && $0.args.hasPrefix("app-server") }
  }

  /// A live reading carries no `source`, and `checked` is the time sbd read the limits, so a reset shows without a
  /// Codex turn.
  @Test func aCodexAccountReportsTheLimitsThatCodexAppServerReads() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    try sbd.writeCodexRateLimits(folder)
    let before = nowMs()

    let row = try sbd.row(try sbd.usageRows(), folder)
    let after = nowMs()
    let reading = try JSONCoding.convert(row, to: AccountUsage.self)

    #expect(row["agent"]?.string == "codex")
    expectLiveLimits(reading)
    #expect(reading.error == nil)
    #expect(reading.signedOut != true)
    #expect(row.object?.keys.contains("source") == false, "\(row.text)")
    let checked = try #require(reading.checked)
    #expect(checked >= before && checked <= after, "\(checked) not in \(before)...\(after)")
    #expect(!appServerCalls(sbd, folder).isEmpty, "\(sbd.codexCalls())")
    let others = sbd.codexCalls().filter { $0.home == folder && $0.args != "login status" }
      .filter { !$0.args.hasPrefix("app-server") }
    #expect(others.isEmpty, "\(others)")
  }

  /// The rollout's limits are 12.5% and 34%, so a reading from the rollout would show those.
  @Test func theLiveLimitsWinOverTheRollout() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    try sbd.writeCodexRollout(folder)
    try sbd.writeCodexRateLimits(folder)

    let row = try sbd.row(try sbd.usageRows(), folder)
    let reading = try JSONCoding.convert(row, to: AccountUsage.self)

    expectLiveLimits(reading)
    #expect(row.object?.keys.contains("source") == false, "\(row.text)")
    #expect(reading.checked != Instance.codexRolloutAt)
  }

  /// A result without a usable window is a failed read, so the reading is the rollout's.
  @Test func aLiveResultWithoutAUsableWindowFallsBackToTheRollout() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    try sbd.writeCodexRollout(folder)
    try sbd.writeCodexRateLimits(folder, text: "{}")

    let row = try sbd.row(try sbd.usageRows(), folder)
    let reading = try JSONCoding.convert(row, to: AccountUsage.self)

    #expect(!appServerCalls(sbd, folder).isEmpty, "\(sbd.codexCalls())")
    #expect(row["source"]?.string == "rollout")
    #expect(reading.limits.map(\.percent) == [12.5, 34])
    #expect(reading.error == nil)
  }

  /// The live read runs only after `codex login status` says the account is signed in.
  @Test func aSignedOutCodexAccountRunsNoLiveRead() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    try sbd.writeCodexRateLimits(folder)
    sbd.signOutOfCodex(folder)

    let reading = try sbd.usage(of: ".codex-work")

    #expect(reading.signedOut == true)
    #expect(reading.limits.isEmpty)
    #expect(appServerCalls(sbd, folder).isEmpty, "\(sbd.codexCalls())")
  }

  /// The rollout is older than the live reading, so it does not replace it.
  @Test func aFailedLiveReadAfterALiveOneKeepsTheLiveReading() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    try sbd.writeCodexRateLimits(folder)
    let first = try sbd.usage(of: ".codex-work")
    try sbd.removeCodexRateLimits(folder)
    try sbd.writeCodexRollout(folder)

    let row = try sbd.row(try sbd.usageRows(), folder)
    let second = try JSONCoding.convert(row, to: AccountUsage.self)

    #expect(appServerCalls(sbd, folder).count == 2, "\(sbd.codexCalls())")
    expectLiveLimits(second)
    #expect(row.object?.keys.contains("source") == false, "\(row.text)")
    #expect(second.checked == first.checked)
    #expect(second.error == nil)
  }

  /// A failed live read without a rollout has no limits and no `checked`, so it does not replace the live reading.
  @Test func aFailedLiveReadWithoutARolloutKeepsTheLiveReading() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    try sbd.writeCodexRateLimits(folder)
    let first = try sbd.usage(of: ".codex-work")
    try sbd.removeCodexRateLimits(folder)

    let second = try sbd.usage(of: ".codex-work")

    #expect(appServerCalls(sbd, folder).count == 2, "\(sbd.codexCalls())")
    expectLiveLimits(second)
    #expect(second.source == nil)
    #expect(second.checked == first.checked)
    #expect(second.error == nil)
  }

  /// A reset shows at the next live read, without a Codex turn.
  @Test func aLaterLiveReadReplacesTheEarlierOne() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    try sbd.writeCodexRateLimits(folder)
    let first = try sbd.usage(of: ".codex-work")
    expectLiveLimits(first)
    try sbd.writeCodexRateLimits(
      folder, text: #"{"rateLimits":{"primary":{"usedPercent":3,"windowDurationMins":10080,"resetsAt":1797800000}}}"#)

    let second = try sbd.usage(of: ".codex-work")

    #expect(second.limits.map(\.percent) == [3])
    #expect(second.source == nil)
    #expect(second.error == nil)
  }

  /// A live read that keeps failing is logged once. A success makes the next failure count as a first one again.
  @Test func sbdLogsTheFirstOfEachRunOfFailedLiveReads() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    func failures() throws -> [Substring] {
      try String(contentsOfFile: sbd.home.log, encoding: .utf8).split(separator: "\n")
        .filter { $0.contains("can't read the live Codex limits of \(folder)") }
    }

    _ = try sbd.usageRows()
    _ = try sbd.usageRows()
    let logged = try failures()
    #expect(logged.count == 1)
    #expect(logged.first?.contains("no stub-rate-limits.json") == true, "\(logged)")

    try sbd.writeCodexRateLimits(folder)
    _ = try sbd.usageRows()
    try sbd.removeCodexRateLimits(folder)
    _ = try sbd.usageRows()
    #expect(try failures().count == 2)
  }

  /// A rollout that Codex wrote after the live reading is newer, so it replaces the live reading.
  @Test func aRolloutNewerThanTheLiveReadingReplacesIt() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    try sbd.writeCodexRateLimits(folder)
    let first = try sbd.usage(of: ".codex-work")
    let firstChecked = try #require(first.checked)
    try sbd.removeCodexRateLimits(folder)
    let reported = (firstChecked / 1000 + 2) * 1000
    let stamp = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(reported) / 1000))
    try sbd.writeCodexRollout(
      folder,
      text:
        #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":55,"window_minutes":300,"resets_at":1797358708},"secondary":null}}}"#
        + "\n")

    let row = try sbd.row(try sbd.usageRows(), folder)
    let second = try JSONCoding.convert(row, to: AccountUsage.self)

    #expect(row["source"]?.string == "rollout", "\(row.text)")
    #expect(second.limits.map(\.percent) == [55])
    #expect(second.checked == reported)
  }

  /// The stub's app-server answers the read only while its stdin is open, as the real app-server does. A client
  /// that closes stdin before it reads the answer gets none.
  @Test(arguments: [(holdsStdinOpen: false, answers: false), (holdsStdinOpen: true, answers: true)])
  func theStubAppServerAnswersTheReadOnlyWhileStdinIsOpen(holdsStdinOpen: Bool, answers: Bool) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sb-stub-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: folder) }
    try String(contentsOfFile: Instance.codexRateLimits, encoding: .utf8)
      .write(toFile: "\(folder)/stub-rate-limits.json", atomically: true, encoding: .utf8)
    let requests = [
      #"{"id":1,"method":"initialize","params":{}}"#, #"{"method":"initialized"}"#,
      #"{"id":2,"method":"account/rateLimits/read","params":{}}"#,
    ]
    let hold = holdsStdinOpen ? #"until grep -qs '"id":2' "$OUT"; do sleep 0.1; done; "# : ""
    var env = ProcessInfo.processInfo.environment
    env["CODEX_HOME"] = folder
    env["SB_HOME"] = nil
    env["STUB"] = Instance.codexStub
    env["OUT"] = "\(folder)/out"

    let r = try runCommand(
      "/bin/sh", ["-c", #"{ printf '%s\n' "$@"; \#(hold)} | "$STUB" app-server | tee "$OUT""#, "sh"] + requests,
      env: env,
      timeout: 60)

    #expect(r.stdout.contains(#""id":1"#), "\(r.stdout) \(r.stderr)")
    #expect(r.stdout.contains(#""id":2"#) == answers, "\(r.stdout) \(r.stderr)")
  }

  /// An app-server that ignores SIGTERM and never answers costs the read sbd's 15 s timeout and the signals'
  /// grace, and the reading is the rollout's. A child of the stub keeps stdout and stderr open after SIGKILL ends the
  /// stub.
  @Test func aCodexAppServerThatHangsFallsBackToTheRolloutInTime() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    try sbd.writeCodexRollout(folder)
    FileManager.default.createFile(atPath: "\(folder)/stub-slow-app-server", contents: nil)
    defer { if let child = sbd.stubPid(".codex-work/stub-app-server-child.pid") { kill(child, SIGKILL) } }
    let started = Date()

    let row = try sbd.row(try sbd.usageRows(), folder)

    #expect(Date().timeIntervalSince(started) < 15 + MCPStdioTransport.killGrace + MCPStdioTransport.stderrGrace + 10)
    let reading = try JSONCoding.convert(row, to: AccountUsage.self)
    #expect(row["source"]?.string == "rollout", "\(row.text)")
    #expect(reading.limits.map(\.percent) == [12.5, 34])
    #expect(reading.error == nil)
    let stub = Int(try #require(sbd.stubPid(".codex-work/stub-app-server.pid")))
    #expect(Processes.waitForExit([stub], seconds: 5).isEmpty, "the stub \(stub) still runs")
  }

  @Test func theTextOutputOfALiveReadingSaysNothingAboutWhenCodexReportedIt() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    try sbd.writeCodexRateLimits(sbd.account(".codex-work"))

    let blocks = try sbd.sb("usage").components(separatedBy: "\n\n")

    let block = try #require(blocks.first { $0.contains(sbd.account(".codex-work")) }, "\(blocks)")
    #expect(block.contains("5-hour"), "\(block)")
    #expect(block.contains("71%"), "\(block)")
    #expect(!block.contains("reported "), "\(block)")
  }

  // MARK: Parity for Claude accounts

  /// A Claude reading keeps every key it had, gains `agent`, and has no Codex-only
  /// `source`. The recorded response has usage credits on, so the row has `credits`.
  @Test func aClaudeReadingHasNoCodexOnlyKeys() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)

    let row = try sbd.row(try sbd.usageRows(), sbd.account("A"))
    let reading = try JSONCoding.convert(row, to: AccountUsage.self)

    #expect(Set(row.object?.keys.map { $0 } ?? []) == ["name", "folder", "limits", "credits", "checked", "agent"])
    #expect(row["agent"]?.string == "claude")
    #expect(row["source"] == nil)
    #expect(reading.limits.map(\.percent) == [47, 20, 0])
    #expect(reading.limits.map(\.label) == ["Session (5h)", "Week (all models)", "Week (Fable)"])
  }

  /// The Claude block of the text output uses the format that Codex accounts
  /// share. Its first line also names the agent, so the test checks only that
  /// line's start and end. The recorded response has usage credits on, so the
  /// block ends with their line.
  @Test func theClaudeTextBlockMatchesTheSharedFormat() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)

    let blocks = try sbd.sb("usage").components(separatedBy: "\n\n")

    let block = try #require(blocks.first { $0.contains(sbd.account("A")) }, "\(blocks)")
    let lines = block.split(separator: "\n").map(String.init)
    #expect(lines.first?.hasPrefix("A · ") == true, "\(lines)")
    #expect(lines.first?.hasSuffix(sbd.account("A")) == true, "\(lines)")
    #expect(
      lines.dropFirst().map { $0.prefix(26) } == [
        "  Session (5h)         47%", "  Week (all models)    20%", "  Week (Fable)          0%",
        "  \(UsageCredits(used: 0, limit: 100_000).summary())".prefix(26),
      ])
  }

  /// The timer reads Codex accounts too, so the app sees their readings.
  @Test func theTimerReadsTheCodexAccount() throws {
    let fake = try FakeUsage()
    let sbd = try instance(fake)
    let folder = sbd.account(".codex-work")
    try sbd.writeCodexRollout(folder)

    try sbd.restart(setting: "usage", to: ["url": .string(fake.url), "pollSeconds": 1, "keychain": false])

    try sbd.waitFor("the timer's Codex reading") {
      try sbd.client.usage().first { $0.folder == folder }?.limits.map(\.percent) == [12.5, 34]
    }
  }
}
