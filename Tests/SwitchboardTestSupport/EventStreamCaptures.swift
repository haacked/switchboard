import Foundation
import Testing

@testable import SwitchboardCore

/// Real GitHub Event Streams output that SwitchboardCoreTests/Fixtures/event-streams holds unchanged. Its
/// README.md says what each file recorded.
public enum EventStreamCaptures {
  public static let folder = coreFixtures.appendingPathComponent("event-streams")

  /// The SSE body of a capture. `curl -i` writes the HTTP headers before the body. sbd reads only the body.
  public static func body(_ file: String) throws -> Data {
    let data = try Data(contentsOf: folder.appendingPathComponent(file))
    guard data.starts(with: Data("HTTP/".utf8)) else { return data }
    let end = try #require(
      data.range(of: Data("\r\n\r\n".utf8)), "\(file) has HTTP headers without a CRLF blank line")
    return Data(data[end.upperBound...])
  }

  /// The events that one chunk of a capture's body gives.
  public static func events(_ file: String) throws -> [SSEEvent] {
    var parser = SSEParser()
    return parser.feed(try body(file))
  }

  /// The events of a capture that carry a CloudEvent, without the end of the stream.
  public static func cloudEvents(_ file: String) throws -> [SSEEvent] {
    try events(file).filter { $0.event != GitHubEventStream.endEvent }
  }

  /// The value of each data line of a capture's body. Every block that GitHub sent has one data line. The body ends
  /// its lines with LF.
  public static func dataLines(_ file: String) throws -> [String] {
    String(decoding: try body(file), as: UTF8.self).split(separator: "\n")
      .filter { $0.hasPrefix("data: ") }.map { String($0.dropFirst(6)) }
  }

  /// The CloudEvents that `gh event listen` printed, one per line.
  public static func listenLines() throws -> [String] {
    String(decoding: try Data(contentsOf: folder.appendingPathComponent("listen-posthog.jsonl")), as: UTF8.self).split(
      separator: "\n"
    ).map(String.init)
  }

  /// A CloudEvent as the decoder should read it. `at` is its time in ms. The decoder cuts the nanoseconds and does not
  /// round them.
  public struct Signal: Sendable {
    public var id: String
    public var kind: PRSignal.Kind
    public var at: Int64
    public var failed = false

    public var type: String {
      switch kind {
      case .checks: "com.github.pull_request.check_suite.status.changed.v1"
      case .review: "com.github.pull_request.review.submitted.v1"
      case .state: "com.github.pull_request.state.changed.v1"
      case .head: "com.github.pull_request.head.changed.v1"
      case .conflict: "com.github.pull_request.merge_conflict.v1"
      default: preconditionFailure("GitHub sends no event type for \(kind)")
      }
    }

    public func signal(_ pr: PRRef) -> PRSignal {
      PRSignal(provider: GitHubEventStream.provider, id: id, target: .pr(pr), kind: kind, at: at, failed: failed)
    }
  }

  public struct Stream: Sendable, CustomTestStringConvertible {
    public var file: String
    public var pr: PRRef
    /// The events that carry a CloudEvent, in the order of the file. That order is not always the order of their
    /// times.
    public var signals: [Signal]
    /// Whether the stream ends with the github.stream.end that a DELETE of the subscription sends.
    public var endsDeleted = false

    public var testDescription: String { file }

    /// The events of the body: each CloudEvent with its id and type on the SSE id and event lines, then the end.
    public func sseEvents() throws -> [SSEEvent] {
      let data = try dataLines(file)
      var events = zip(signals, data).map { SSEEvent(id: $0.id, event: $0.type, data: $1) }
      if endsDeleted, let end = data.last { events.append(SSEEvent(event: GitHubEventStream.endEvent, data: end)) }
      return events
    }
  }

  /// The lines of listen-posthog.jsonl. The stream in sse-posthog.raw sent the last four.
  public static let listen = [
    Signal(id: "eda99af6-1b29-5b9f-bd76-8c18b74e3ad1", kind: .checks, at: 1_795_560_739_563),
    Signal(id: "22e4d788-bb21-5fb5-b3b5-0b1c8577125d", kind: .checks, at: 1_795_560_837_049),
    Signal(id: "686135e8-fa2c-4cc8-b6c4-9d65942a0ae2", kind: .review, at: 1_795_560_956_151),
    Signal(id: "ce1715e1-1af7-536a-9f0f-96f5f53ff7ba", kind: .checks, at: 1_795_560_955_276),
    Signal(id: "1e6d21c7-0c30-5483-941b-8a3643083c81", kind: .checks, at: 1_795_560_959_479),
    Signal(id: "5145c08a-b6ec-5e3b-b44a-4d5cc40cb6e5", kind: .checks, at: 1_795_560_966_948),
    Signal(id: "4d99aadf-29c5-5e9d-805f-59bffbb09d31", kind: .checks, at: 1_795_560_968_155),
    Signal(id: "c4d418ad-a7cf-53aa-8510-633e7c0576fd", kind: .checks, at: 1_795_561_319_127),
    Signal(id: "f80acb0d-d655-509d-ba3a-018dfd689568", kind: .checks, at: 1_795_561_438_199, failed: true),
    Signal(id: "73ba4134-9e02-5c68-aebd-aeda33c840bd", kind: .checks, at: 1_795_561_486_673, failed: true),
    Signal(id: "62fb0ed0-800b-5ee1-b92a-03f897fa6569", kind: .checks, at: 1_795_561_528_648),
  ]

  public static let streams = [
    Stream(file: "sse-520.raw", pr: PRRef(repo: "haacked/switchboard", number: 520), signals: []),
    Stream(
      file: "sse-posthog.raw", pr: PRRef(repo: "PostHog/posthog", number: 141619), signals: Array(listen.suffix(4))),
    Stream(
      file: "sse-543.raw", pr: PRRef(repo: "haacked/switchboard", number: 543),
      signals: [
        Signal(id: "a96adb21-9065-4f80-9676-ee662565f6e5", kind: .head, at: 1_795_656_449_559),
        Signal(id: "cdb9c6cb-d446-5e49-b8d9-6fd3e1a77d98", kind: .checks, at: 1_795_656_461_686),
        Signal(id: "8ccf1880-9cfc-549d-ba2d-597887f5aeca", kind: .checks, at: 1_795_656_463_187),
        Signal(id: "3150d92f-08b7-4970-9b69-ec369c2b73c1", kind: .head, at: 1_795_657_071_658),
        Signal(id: "196cbfd5-e944-4f5c-856e-6571f7a9e086", kind: .state, at: 1_795_657_071_294),
        Signal(id: "a06b7163-58b9-599a-b7e8-307d4d82d426", kind: .checks, at: 1_795_657_082_211),
      ], endsDeleted: true),
    Stream(
      file: "sse-197-deleted.raw", pr: PRRef(repo: "haacked/switchboard", number: 197), signals: [], endsDeleted: true),
  ]
}
