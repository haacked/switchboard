import Foundation
import Testing

@testable import SwitchboardCore

private let workspace = "devbox-tester"
private let host = "devbox"

/// A box that sbd refuses to start or create, and the reason that says what the user does about it.
struct GoneBox: CustomTestStringConvertible, Sendable {
  var status: String
  var error: String
  var reason: String

  var testDescription: String { status }
}

private let goneBoxes = [
  GoneBox(
    status: "absent", error: "coder list lists no workspace \(workspace)",
    reason: "\(workspace) doesn't exist. Create it with `hogli devbox:start`, then run `sb host connect \(host)`"),
  GoneBox(
    status: "deleted", error: "coder list shows \(workspace) as deleted",
    reason: "\(workspace) was deleted. Create it again with `hogli devbox:start`, then run `sb host connect \(host)`"),
  GoneBox(
    status: "deleting", error: "coder list shows \(workspace) as deleting",
    reason: "\(workspace) is being deleted. Once `coder list` no longer lists it, create it again with "
      + "`hogli devbox:start`, then run `sb host connect \(host)`"),
]

@Suite struct BoxFactTests {
  /// The event keeps its format, and the reason that sbd builds from it says what to do.
  @Test(arguments: goneBoxes)
  func aGoneBoxSaysHowToCreateItAgain(_ gone: GoneBox) {
    let fact = BoxFact.gone(workspace, status: gone.status)

    #expect(fact.data == ["workspace": .string(workspace), "state": "failed", "error": .string(gone.error)])
    #expect(BoxFact(fact.data) == fact)
    #expect(fact.reason(host: host, now: 0) == gone.reason)
  }

  @Test func aWorkspaceThatIsNotTheUsersDevboxSaysToFixTheConfig() throws {
    let refusal = try #require(throws: APIError.self) {
      try HogliStart.argv(workspace: "devbox-shared", owner: "tester", create: false)
    }
    let fact = BoxFact(workspace: "devbox-shared", state: .failed, error: "\(refusal)")

    #expect(
      fact.reason(host: host, now: 0)
        == "\(refusal). Set the host's `workspace` in config.json to one of your own hogli devboxes")
    #expect(!fact.reason(host: host, now: 0).contains("to try again"))
  }

  /// A failure of hogli itself may pass on a later start, so its reason says how to start the box again.
  @Test func aFailedStartSaysToConnectAgain() {
    let fact = BoxFact(workspace: workspace, state: .failed, error: "VcpuLimitExceeded: no capacity")

    #expect(
      fact.reason(host: host, now: 0)
        == "\(workspace) didn't start: VcpuLimitExceeded: no capacity. Run `sb host connect \(host)` to try again."
    )
  }

  /// A host with `autoStart` on starts its box only when a message or a request asks for it.
  @Test func aStoppedBoxThatNothingAskedForSaysWhatStartsIt() {
    let fact = BoxFact(workspace: workspace, state: .stopped, error: BoxFact.unasked)
    let off = BoxFact(workspace: workspace, state: .stopped)

    #expect(
      fact.reason(host: host, now: 0)
        == "\(workspace) is stopped, and no message or request asked sbd to start it. Send a message, run `sb open`, "
        + "or run `sb host connect \(host)`")
    #expect(
      off.reason(host: host, now: 0) == "\(workspace) is stopped, and autoStart is off. Run `sb host connect \(host)`")
  }

  /// A request that runs no claude never starts the box, whatever the host's `autoStart` says.
  @Test func aRefusedRequestOnAStoppedBoxSaysHowToStartIt() {
    let stopped = BoxFact(workspace: workspace, state: .stopped)
    let starting = BoxFact(workspace: workspace, state: .starting)

    #expect(stopped.refusal(host: host, now: 0) == "\(workspace) is stopped. Run `sb host connect \(host)` to start it")
    #expect(starting.refusal(host: host, now: 0) == "Starting \(workspace)")
  }

  /// `sb host connect` refuses a perSession host, so the lines of a per-session box name `sb open` instead.
  @Test func aStoppedPerSessionBoxSaysToOpenTheSession() {
    let stopped = BoxFact(workspace: workspace, state: .stopped)
    let unasked = BoxFact(workspace: workspace, state: .stopped, error: BoxFact.unasked)

    #expect(
      stopped.refusal(host: host, now: 0, session: "s1") == "\(workspace) is stopped. Run `sb open s1` to start it")
    #expect(
      stopped.reason(host: host, now: 0, perSession: true)
        == "\(workspace) is stopped, and autoStart is off. Run `sb open` on the session to start it")
    #expect(
      unasked.reason(host: host, now: 0, perSession: true)
        == "\(workspace) is stopped, and no message or request asked sbd to start it. Send a message or run `sb open` "
        + "on the session")
  }

  @Test func aFailedPerSessionBoxGivesTheFailureAlone() {
    let failed = BoxFact(workspace: workspace, state: .failed, error: "VcpuLimitExceeded: no capacity")
    let gone = BoxFact.gone(workspace, status: "absent")

    #expect(
      failed.reason(host: host, now: 0, perSession: true)
        == "\(workspace) didn't start: VcpuLimitExceeded: no capacity")
    #expect(
      gone.reason(host: host, now: 0, perSession: true)
        == "\(workspace) didn't start: coder list lists no workspace \(workspace)")
    for line in [
      failed.reason(host: host, now: 0, perSession: true), gone.reason(host: host, now: 0, perSession: true),
      failed.refusal(host: host, now: 0, session: "s1"), gone.refusal(host: host, now: 0, session: "s1"),
    ] {
      #expect(!line.contains("sb host connect"))
    }
  }

  /// The event keeps the time of the next start, so the reason names it.
  @Test func aRetryingBoxKeepsItsRetryTime() {
    let fact = BoxFact(workspace: workspace, state: .retrying, error: "no capacity", retryAt: 3_600_000)

    #expect(BoxFact(fact.data) == fact)
    let reason = fact.reason(host: host, now: 0)
    #expect(reason.hasPrefix("\(workspace) didn't start: no capacity. Tries again at "))
    #expect(!reason.contains("a later tick"))
  }
}
