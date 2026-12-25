import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// What sbd does with each check of the prompt box for a held message (#747). The facts and the checks use times that
/// the test sets, so no test waits.
@Suite struct PromptBoxServiceTests {
  static let launch: Int64 = 1_000
  /// The first check, long after the launch's SessionStart settled.
  static let first: Int64 = 100_000
  static let limit = Service.promptBoxMs

  /// One thing that happens on the state queue, at a time after `first`.
  enum Step: Sendable {
    /// A check of the launch's screen, or nil for a capture that failed.
    case check(Int64, ClaudeScreen.PromptBoxState?, launch: Int64 = PromptBoxServiceTests.launch)
    /// An event that claude or sbd recorded.
    case event(Int64, String)
  }

  /// Adds an idle session whose claude started at `launch`, and folds the events into its facts.
  static func addSession(_ service: Service, _ events: [Event] = []) throws {
    try service.addLive("s1", name: "t")
    service.queue.sync {
      for e in [event("started", launch), event("SessionStart", launch + 1_000)] + events {
        service.entries["s1"]?.facts.apply(e)
      }
    }
  }

  static func run(_ service: Service, _ steps: [Step]) {
    service.queue.sync {
      for step in steps {
        switch step {
        case .check(let t, let reading, let launch):
          service.notePromptBox("s1", reading, launch: launch, now: first + t)
        case .event(let t, let kind):
          service.entries["s1"]?.facts.apply(event(kind, first + t))
        }
      }
    }
  }

  static func promptBoxEvents(_ service: Service) throws -> [Event] {
    try service.store.events(session: "s1", kinds: ["prompt_box"])
  }

  /// The `shown` of each `prompt_box` event that the steps recorded on a new session.
  static func shown(after steps: [Step]) throws -> [Bool?] {
    var shown: [Bool?] = []
    try withService { service, _ in
      try addSession(service)
      run(service, steps)
      shown = try promptBoxEvents(service).map { $0.data["shown"]?.bool }
    }
    return shown
  }

  // MARK: The threshold

  @Test func noBoxForLessThanTheLimitRecordsNothing() throws {
    #expect(try Self.shown(after: [.check(0, .missing), .check(Self.limit - 1, .missing)]) == [])
  }

  @Test func noBoxForTheLimitIsRecordedOnce() throws {
    let steps: [Step] = [
      .check(0, .missing), .check(Self.limit, .missing), .check(Self.limit + 2_000, .missing),
      .check(3 * Self.limit, .missing),
    ]

    #expect(try Self.shown(after: steps) == [false])
  }

  // MARK: A capture that failed

  @Test func aFailedCaptureDoesNotStartTheCount() throws {
    #expect(try Self.shown(after: [.check(0, nil), .check(Self.limit, .missing)]) == [])
  }

  @Test func aFailedCaptureDoesNotEndTheCount() throws {
    let steps: [Step] = [.check(0, .missing), .check(30_000, nil), .check(Self.limit, .missing)]

    #expect(try Self.shown(after: steps) == [false])
  }

  @Test func aFailedCaptureAtTheLimitRecordsNothing() throws {
    #expect(try Self.shown(after: [.check(0, .missing), .check(Self.limit, nil)]) == [])
  }

  @Test func aFailedCaptureDoesNotSayThatTheBoxIsBack() throws {
    let steps: [Step] = [.check(0, .missing), .check(Self.limit, .missing), .check(Self.limit + 2_000, nil)]

    #expect(try Self.shown(after: steps) == [false])
  }

  // MARK: A box

  @Test func aDraftInTheBoxNeverRecords() throws {
    let steps: [Step] = [.check(0, .typed), .check(Self.limit, .typed), .check(3 * Self.limit, .typed)]

    #expect(try Self.shown(after: steps) == [])
  }

  @Test(arguments: [ClaudeScreen.PromptBoxState.empty, .typed])
  func aBoxStartsTheCountAgain(_ box: ClaudeScreen.PromptBoxState) throws {
    let steps: [Step] = [
      .check(0, .missing), .check(30_000, box), .check(32_000, .missing), .check(31_999 + Self.limit, .missing),
    ]

    #expect(try Self.shown(after: steps) == [])
    #expect(try Self.shown(after: steps + [.check(32_000 + Self.limit, .missing)]) == [false])
  }

  @Test(arguments: [ClaudeScreen.PromptBoxState.empty, .typed])
  func aBoxAfterTheRecordIsRecordedOnce(_ box: ClaudeScreen.PromptBoxState) throws {
    let steps: [Step] = [
      .check(0, .missing), .check(Self.limit, .missing), .check(Self.limit + 2_000, box),
      .check(Self.limit + 4_000, box),
    ]

    #expect(try Self.shown(after: steps) == [false, true])
  }

  // MARK: Turns and launches

  /// sbd checks no screen while a turn runs, so the time before the turn's end says nothing about the box after it.
  @Test func aTurnBetweenTwoChecksStartsTheCountAtItsEnd() throws {
    let steps: [Step] = [
      .check(0, .missing), .event(10_000, "UserPromptSubmit"), .event(50_000, "Stop"),
      .check(49_999 + Self.limit, .missing),
    ]

    #expect(try Self.shown(after: steps) == [])
    #expect(try Self.shown(after: steps + [.check(50_000 + Self.limit, .missing)]) == [false])
  }

  @Test func checksWhileATurnRunsAreIgnored() throws {
    let steps: [Step] = [
      .check(0, .missing), .event(1_000, "UserPromptSubmit"), .check(2_000, .missing),
      .check(2 * Self.limit, .missing),
    ]

    #expect(try Self.shown(after: steps) == [])
  }

  @Test func aSessionStartStartsTheCountAgain() throws {
    let steps: [Step] = [
      .check(0, .missing), .event(40_000, "SessionStart"), .check(39_999 + Self.limit, .missing),
    ]

    #expect(try Self.shown(after: steps) == [])
    #expect(try Self.shown(after: steps + [.check(40_000 + Self.limit, .missing)]) == [false])
  }

  @Test func aNewLaunchStartsTheCountAgain() throws {
    let relaunch = Self.first + 30_000
    let steps: [Step] = [
      .check(0, .missing), .event(30_000, "resumed"), .event(31_000, "SessionStart"),
      .check(30_999 + Self.limit, .missing, launch: relaunch),
    ]

    #expect(try Self.shown(after: steps) == [])
    #expect(try Self.shown(after: steps + [.check(31_000 + Self.limit, .missing, launch: relaunch)]) == [false])
  }

  @Test func aCheckOfAnEarlierLaunchsScreenDoesNotCount() throws {
    let steps: [Step] = [
      .event(0, "resumed"), .event(1_000, "SessionStart"), .check(10_000, .missing),
      .check(10_000 + 2 * Self.limit, .missing),
    ]

    #expect(try Self.shown(after: steps) == [])
  }

  @Test func aBoxOnAnEarlierLaunchsScreenDoesNotSayThatTheBoxIsBack() throws {
    let steps: [Step] = [
      .check(0, .missing), .check(Self.limit, .missing), .check(Self.limit + 2_000, .empty, launch: Self.launch - 1),
    ]

    #expect(try Self.shown(after: steps) == [false])
  }

  // MARK: A restart of sbd

  /// A restarted sbd reads the facts from the log and has no count.
  @Test(arguments: [ClaudeScreen.PromptBoxState.missing, .empty, .typed])
  func afterARestartOnlyABoxAddsAnEvent(_ reading: ClaudeScreen.PromptBoxState) throws {
    let expected: [Bool?] = reading == .missing ? [false] : [false, true]
    try withService { service, _ in
      try Self.addSession(service)
      Self.run(service, [.check(0, .missing), .check(Self.limit, .missing)])
      try Self.addSession(service, try Self.promptBoxEvents(service))

      Self.run(service, [.check(2 * Self.limit, reading), .check(4 * Self.limit, reading)])

      #expect(try Self.promptBoxEvents(service).map { $0.data["shown"]?.bool } == expected)
    }
  }
}
