import Foundation
import Testing

@testable import SwitchboardCore

/// How sbd reads the events of one PR's Event Streams subscription.
@Suite struct GitHubEventStreamTests {
  private static let pr = PRRef(repo: "PostHog/posthog", number: 141619)
  private static let checkSuiteType = "com.github.pull_request.check_suite.status.changed.v1"

  /// An event as the stream sends it: the SSE id and event lines name the CloudEvent's id and type.
  private static func event(
    _ type: String, id: String = "e1", conclusion: String? = nil, time: String = "2026-11-24T22:52:19Z"
  ) -> SSEEvent {
    let data =
      conclusion.map { #"{"api_url":"https://api.github.com/x","conclusion":"\#($0)"}"# }
      ?? #"{"api_url":"https://api.github.com/x"}"#
    return SSEEvent(
      id: id, event: type,
      data: #"{"specversion":"1.0","id":"\#(id)","type":"\#(type)","time":"\#(time)","data":\#(data)}"#)
  }

  private static func signal(_ message: GitHubEventStream.Message) -> PRSignal? {
    guard case .signal(let s) = message else { return nil }
    return s
  }

  @Test func theProviderIsGitHubEvents() {
    #expect(GitHubEventStream.provider == "github-events")
  }

  @Test func theEventTypesAreTheFivePRTypesSorted() {
    #expect(
      GitHubEventStream.eventTypes == [
        "com.github.pull_request.check_suite.status.changed.v1",
        "com.github.pull_request.head.changed.v1",
        "com.github.pull_request.merge_conflict.v1",
        "com.github.pull_request.review.submitted.v1",
        "com.github.pull_request.state.changed.v1",
      ])
  }

  @Test(
    arguments: zip(
      [
        "com.github.pull_request.check_suite.status.changed.v1", "com.github.pull_request.review.submitted.v1",
        "com.github.pull_request.state.changed.v1", "com.github.pull_request.head.changed.v1",
        "com.github.pull_request.merge_conflict.v1", "com.github.pull_request.labeled.v1",
      ],
      [.checks, .review, .state, .head, .conflict, .other] as [PRSignal.Kind]))
  func eachTypeGivesItsKind(_ type: String, _ kind: PRSignal.Kind) {
    #expect(Self.signal(GitHubEventStream.decode(Self.event(type), pr: Self.pr))?.kind == kind)
  }

  @Test(arguments: ["failure", "timed_out", "cancelled", "action_required", "startup_failure"])
  func aCheckSuiteWithAFailedConclusionIsFailed(_ conclusion: String) {
    let s = Self.signal(GitHubEventStream.decode(Self.event(Self.checkSuiteType, conclusion: conclusion), pr: Self.pr))

    #expect(s?.kind == .checks)
    #expect(s?.failed == true)
  }

  @Test(arguments: ["success", "skipped", "neutral"])
  func aCheckSuiteWithAnotherConclusionIsNotFailed(_ conclusion: String) {
    let s = Self.signal(GitHubEventStream.decode(Self.event(Self.checkSuiteType, conclusion: conclusion), pr: Self.pr))

    #expect(s?.kind == .checks)
    #expect(s?.failed == false)
  }

  /// The types whose payloads the recorded runs didn't include decode like the recorded ones.
  @Test(
    arguments: zip(
      [
        "com.github.pull_request.head.changed.v1", "com.github.pull_request.state.changed.v1",
        "com.github.pull_request.merge_conflict.v1",
      ],
      [.head, .state, .conflict] as [PRSignal.Kind]))
  func aPREventIsASignalForTheSubscriptionsPR(_ type: String, _ kind: PRSignal.Kind) {
    #expect(
      GitHubEventStream.decode(Self.event(type, id: "u1"), pr: Self.pr)
        == .signal(
          PRSignal(
            provider: "github-events", id: "u1", target: .pr(Self.pr), kind: kind, at: 1_795_560_739_000,
            failed: false)))
  }

  @Test func theCloudEventIdWinsOverTheSSEId() {
    var sse = Self.event(Self.checkSuiteType, id: "cloud")
    sse.id = "wire"

    #expect(Self.signal(GitHubEventStream.decode(sse, pr: Self.pr))?.id == "cloud")
  }

  @Test func withoutACloudEventIdTheSSEIdNamesTheSignal() {
    let sse = SSEEvent(
      id: "wire", event: Self.checkSuiteType,
      data: #"{"type":"\#(Self.checkSuiteType)","time":"2026-11-24T22:52:19Z","data":{"conclusion":"success"}}"#)

    #expect(Self.signal(GitHubEventStream.decode(sse, pr: Self.pr))?.id == "wire")
  }

  @Test func anUnknownTypeIsAnOtherSignalThatIsNotFailed() {
    let s = Self.signal(
      GitHubEventStream.decode(Self.event("com.github.pull_request.renamed.v2", conclusion: "failure"), pr: Self.pr))

    #expect(s?.kind == .other)
    #expect(s?.failed == false)
  }

  @Test func aStreamEndForADeletedSubscriptionGivesItsOutcomeAndReason() {
    let sse = SSEEvent(event: "github.stream.end", data: #"{"outcome":"subscription_ended","reason":"deleted"}"#)

    #expect(GitHubEventStream.decode(sse, pr: Self.pr) == .end(outcome: "subscription_ended", reason: "deleted"))
  }

  @Test func aStreamEndThatAsksForAReconnectHasNoReason() {
    let sse = SSEEvent(event: "github.stream.end", data: #"{"outcome":"reconnect"}"#)

    #expect(GitHubEventStream.decode(sse, pr: Self.pr) == .end(outcome: "reconnect", reason: nil))
  }

  @Test(arguments: ["not json", "", "{", "[1,2]", "42", #""text""#])
  func dataThatIsNotAJSONObjectIsIgnored(_ data: String) {
    let sse = SSEEvent(id: "x", event: Self.checkSuiteType, data: data)

    #expect(GitHubEventStream.decode(sse, pr: Self.pr) == .ignored)
  }

  @Test func aStreamEndWhoseDataIsNotJSONIsIgnored() {
    #expect(GitHubEventStream.decode(SSEEvent(event: "github.stream.end", data: "bye"), pr: Self.pr) == .ignored)
  }

  @Test(arguments: EventStreamCaptures.streams)
  func eachCapturedEventDecodesToItsSignal(_ stream: EventStreamCaptures.Stream) throws {
    let events = try EventStreamCaptures.cloudEvents(stream.file)

    #expect(
      events.map { GitHubEventStream.decode($0, pr: stream.pr) }
        == stream.signals.map { .signal($0.signal(stream.pr)) })
  }

  /// `gh event listen` prints the CloudEvent without the SSE id and event lines.
  @Test func eachEventThatGhEventListenPrintedDecodesToItsSignal() throws {
    let lines = try EventStreamCaptures.listenLines()

    #expect(
      lines.map { GitHubEventStream.decode(SSEEvent(data: $0), pr: Self.pr) }
        == EventStreamCaptures.listen.map { .signal($0.signal(Self.pr)) })
  }

  @Test(arguments: EventStreamCaptures.streams.filter { !$0.signals.isEmpty })
  func theSSEIdAndEventOfACapturedEventAreItsCloudEventIdAndType(_ stream: EventStreamCaptures.Stream) throws {
    let events = try EventStreamCaptures.cloudEvents(stream.file)

    #expect(events.count == stream.signals.count)
    for event in events {
      let cloud = JSON.parse(event.data)
      #expect(event.id != nil)
      #expect(cloud?["id"]?.string == event.id)
      #expect(cloud?["type"]?.string == event.event)
    }
  }

  @Test(arguments: EventStreamCaptures.streams.filter(\.endsDeleted))
  func aCapturedStreamEndsWithADeletedSubscription(_ stream: EventStreamCaptures.Stream) throws {
    let last = try #require(try EventStreamCaptures.events(stream.file).last)

    #expect(last.event == GitHubEventStream.endEvent)
    #expect(GitHubEventStream.decode(last, pr: stream.pr) == .end(outcome: "subscription_ended", reason: "deleted"))
  }
}
