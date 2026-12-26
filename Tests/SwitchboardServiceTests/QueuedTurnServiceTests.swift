import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// Which queued messages hold a session's turn-replaced verdict in Waiting.
@Suite struct QueuedTurnServiceTests {
  static let now: Int64 = 10 * 60_000

  static func entry(_ texts: [String], queued: Bool, startedFromQueue: Bool = false, launch: Int64? = nil)
    -> Service.Entry
  {
    var e = Service.Entry(
      session: Session(id: "s1", name: "t", cwd: "/tmp", branch: nil, claudeSessionId: "c", model: nil, created: 0))
    e.pending = texts.map { Service.QueuedMessage(text: $0, sent: nil) }
    e.queuedSince = queued ? 1 : nil
    e.startedFromQueue = startedFromQueue ? now - 5_000 : nil
    e.facts.lastLaunch = launch
    return e
  }

  static func startsTurn(_ e: Service.Entry) throws -> Bool {
    var result = false
    try withService { service, _ in result = service.queue.sync { service.messageStartsTurn(e, now: now) } }
    return result
  }

  @Test func aQueuedPromptStartsATurn() throws {
    #expect(try Self.startsTurn(Self.entry(["hello"], queued: true)))
  }

  @Test func aQueuedStartWithoutAMessageStartsNoTurn() throws {
    #expect(try !Self.startsTurn(Self.entry([], queued: true)))
  }

  @Test(arguments: ["/compact", "/clear"])
  func aQueuedBuiltInCommandStartsNoTurn(_ command: String) throws {
    #expect(try !Self.startsTurn(Self.entry([command], queued: true)))
  }

  @Test func theMessageOfAStartThatRanStillStartsATurn() throws {
    #expect(try Self.startsTurn(Self.entry(["hello"], queued: false, startedFromQueue: true, launch: Self.now - 1_000)))
  }

  /// A claude that hangs before it takes the message must not keep the session out of the Inbox.
  @Test func theMessageOfAStartThatRanLongAgoStopsCounting() throws {
    let launch = Self.now - SessionFacts.launchPromptWindowMs

    #expect(try !Self.startsTurn(Self.entry(["hello"], queued: false, startedFromQueue: true, launch: launch)))
  }

  /// The message of a claude that exited waits for the next launch, which a hold would hide.
  @Test func theMessageOfAStartThatExitedStopsCounting() throws {
    var e = Self.entry(["hello"], queued: false, startedFromQueue: true, launch: Self.now - 2_000)
    e.facts.lastExit = Self.now - 1_000

    #expect(try !Self.startsTurn(e))
  }

  /// After a queued start runs, the pasted message leaves `pending`, and `inFlight` shows it before the paste
  /// worker records `pasting`.
  @Test func theMessageOfAStartThatRanIsHeldWhileItIsOnItsWay() throws {
    var e = Self.entry([], queued: false, startedFromQueue: true, launch: Self.now - 1_000)
    e.inFlight = Service.InFlight(Self.now - 500)

    #expect(try Self.startsTurn(e))
  }

  /// A pasted built-in command sets `inFlight` but starts no turn.
  @Test func aBuiltInCommandInFlightStartsNoTurn() throws {
    var e = Self.entry([], queued: false, startedFromQueue: true, launch: Self.now - 1_000)
    e.inFlight = Service.InFlight(Self.now - 500, startsTurn: false)

    #expect(try !Self.startsTurn(e))
  }

  @Test(arguments: [
    (1, "1st"), (2, "2nd"), (3, "3rd"), (4, "4th"), (11, "11th"), (12, "12th"), (13, "13th"), (21, "21st"),
    (111, "111th"),
  ])
  func anOrdinalTakesTheRightSuffix(_ n: Int, _ text: String) {
    #expect(Service.ordinal(n) == text)
  }

  @Test func aMessageToASessionThatDidNotQueueStartsNoHold() throws {
    #expect(try !Self.startsTurn(Self.entry(["hello"], queued: false, launch: Self.now - 1_000)))
  }
}
