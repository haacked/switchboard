import Foundation

/// One API request of a session's claude, or one call that a request's advisor tool made, as the `token_requests`
/// table stores it.
public struct TokenRequest: Equatable, Sendable {
  /// The API's message id and request id, joined by a space. An advisor call adds its place in the request.
  public var key: String
  public var t: Int64
  public var model: String
  /// Whether a subagent made the request.
  public var subagent: Bool
  /// Whether the row is an advisor call. The API leaves the tokens of advisor calls out of the request's own counts.
  public var advisor: Bool
  public var usage: TokenCounts

  public init(
    key: String, t: Int64, model: String, subagent: Bool = false, advisor: Bool = false, usage: TokenCounts
  ) {
    self.key = key
    self.t = t
    self.model = model
    self.subagent = subagent
    self.advisor = advisor
    self.usage = usage
  }
}

/// Reads the API requests that a Claude transcript records.
public enum TokenTranscript {
  private struct Line: Decodable {
    struct Message: Decodable {
      var id: String?
      var model: String?
      var usage: Usage?
    }
    var type: String?
    var isSidechain: Bool?
    var timestamp: String?
    var requestId: String?
    var uuid: String?
    var message: Message?
  }

  private struct Usage: Decodable {
    struct Iteration: Decodable {
      var type: String?
      var model: String?
      var input_tokens: Int?
      var output_tokens: Int?
      var cache_read_input_tokens: Int?
      var cache_creation_input_tokens: Int?

      var counts: TokenCounts {
        TokenCounts(
          input: input_tokens ?? 0, output: output_tokens ?? 0, cacheRead: cache_read_input_tokens ?? 0,
          cacheWrite: cache_creation_input_tokens ?? 0)
      }
    }
    var iterations: [Iteration]?
    var counts: TokenCounts

    private enum CodingKeys: String, CodingKey { case iterations }

    init(from decoder: Decoder) throws {
      counts = try Iteration(from: decoder).counts
      iterations = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(
        [Iteration].self, forKey: .iterations)
    }
  }

  private static let usageMark = Data(#""usage""#.utf8)
  private static let assistantMark = Data(#""assistant""#.utf8)

  /// The requests that the lines record, one for each line of a request, so a request can repeat. `subagentFile`
  /// says that the lines come from a subagent's transcript. `now` stands in for a missing timestamp.
  public static func requests(in lines: Data, subagentFile: Bool, now: Int64) -> [TokenRequest] {
    lines.split(separator: UInt8(ascii: "\n")).flatMap { line in
      // Most of a transcript is tool results, which the byte search skips without decoding them.
      guard line.range(of: usageMark) != nil, line.range(of: assistantMark) != nil else { return [TokenRequest]() }
      return autoreleasepool { requests(line: Data(line), subagentFile: subagentFile, now: now) }
    }
  }

  private static func requests(line: Data, subagentFile: Bool, now: Int64) -> [TokenRequest] {
    // Claude Code writes a synthetic assistant line for an API error, which no request produced.
    guard let line = try? JSONCoding.decoder.decode(Line.self, from: line), line.type == "assistant",
      let message = line.message, let usage = message.usage, let model = message.model, model != "<synthetic>",
      let id = message.id ?? line.uuid
    else { return [] }
    let key = "\(id) \(line.requestId ?? "")"
    let t = line.timestamp.flatMap(Transcript.milliseconds) ?? now
    let subagent = subagentFile || line.isSidechain == true
    let iterations = usage.iterations ?? []
    let own = iterations.filter { $0.type == "message" }.reduce(TokenCounts()) { $0 + $1.counts }
    // Some lines have zeros in the usage's own counts and the real counts only in its iterations.
    let counts = TokenCounts(
      input: max(usage.counts.input, own.input), output: max(usage.counts.output, own.output),
      cacheRead: max(usage.counts.cacheRead, own.cacheRead), cacheWrite: max(usage.counts.cacheWrite, own.cacheWrite))
    let advisors = iterations.filter { $0.type == "advisor_message" }.enumerated().map { i, call in
      TokenRequest(
        key: "\(key) advisor \(i)", t: t, model: call.model ?? model, subagent: subagent, advisor: true,
        usage: call.counts)
    }
    return [TokenRequest(key: key, t: t, model: model, subagent: subagent, usage: counts)] + advisors
  }

  /// Reads the file's complete lines from byte `offset` on, in chunks of about `chunk` bytes. `body` gets each
  /// chunk's requests and the offset after the chunk's last line. A line that claude is still writing stays unread.
  /// A file shorter than `offset` is not the file that `offset` measured, so the read starts at 0.
  public static func read(
    _ path: String, from offset: UInt64, subagentFile: Bool, on machine: any Machine, now: Int64,
    chunk: Int = 4 << 20, _ body: ([TokenRequest], UInt64) throws -> Void
  ) rethrows {
    guard let size = machine.size(path) else { return }
    var offset = size < offset ? 0 : offset
    var count = chunk
    while offset < size {
      let step: UInt64? = try autoreleasepool {
        guard let data = machine.read(path, from: offset, count: count), !data.isEmpty else { return nil }
        guard let newline = data.lastIndex(of: UInt8(ascii: "\n")) else {
          guard data.count == count else { return nil }
          count *= 2
          return 0
        }
        let consumed = UInt64(newline - data.startIndex + 1)
        try body(requests(in: data[...newline], subagentFile: subagentFile, now: now), offset + consumed)
        count = chunk
        return consumed
      }
      guard let step else { return }
      offset += step
    }
  }

  /// The transcripts of the conversation's subagents, which claude keeps in `subagents` in the folder named after
  /// the conversation.
  public static func subagentFiles(of transcript: String, on machine: any Machine) -> [String] {
    func files(_ folder: String) -> [String] {
      machine.list(folder).sorted().flatMap { name -> [String] in
        let path = "\(folder)/\(name)"
        if name.hasSuffix(".jsonl") { return [path] }
        return machine.isFolder(path) ? files(path) : []
      }
    }
    return files("\((transcript as NSString).deletingPathExtension)/subagents")
  }
}

/// What a session's token totals say about the session. `token_sessions` keeps it after the session's removal.
public struct TokenSession: Codable, Equatable, Sendable {
  public struct PR: Codable, Equatable, Sendable {
    public var number: Int
    public var url: String
    /// owner/name.
    public var repo: String
    /// The state that sbd last read. After the session's removal, sbd reads it no more.
    public var state: PRState

    public init(_ pr: PullRequest) {
      number = pr.number
      url = pr.url
      repo = pr.repo
      state = pr.state
    }
  }

  public var session: String
  public var name: String
  public var kind: SessionKind
  public var cwd: String
  /// The main checkout that sbd made the session's worktree from, or nil when sbd made none.
  public var repo: String?
  public var branch: String?
  public var pr: PR?
  /// The numbers of the session's other PRs, without their repos, or nil when it had none.
  public var earlierPRs: [Int]?
  public var created: Int64?
  /// When sbd removed the session, or nil while it exists.
  public var removed: Int64?

  public init(_ session: Session, branch: String?, pr: PullRequest?, earlierPRs: [Int] = [], removed: Int64? = nil) {
    self.session = session.id
    name = session.name
    kind = session.kind
    cwd = session.cwd
    repo = session.repo
    self.branch = branch
    self.pr = pr.map(PR.init)
    self.earlierPRs = earlierPRs.isEmpty ? nil : earlierPRs
    created = session.created
    self.removed = removed
  }
}

/// The requests and tokens of one session for one local day, model, and kind of caller.
public struct TokenRow: Codable, Equatable, Sendable {
  /// The local day, as yyyy-MM-dd.
  public var day: String
  public var model: String
  public var subagent: Bool
  public var advisor: Bool
  public var requests: Int
  public var usage: TokenCounts
}

/// What `sb usage sessions` shows: the tokens of each session, with the most output first.
public struct SessionTokensReport: Codable, Equatable, Sendable {
  public struct Entry: Codable, Equatable, Sendable {
    public var info: TokenSession
    /// The sums of `rows`.
    public var requests: Int
    public var usage: TokenCounts
    public var rows: [TokenRow]
  }

  public var since: Int64?
  /// Whether sbd is still reading transcripts, so the totals can be too low.
  public var reading: Bool
  public var sessions: [Entry]

  /// `rows` holds each session's rows by its id. A session that `info` lacks has no entry.
  public static func build(
    _ rows: [String: [TokenRow]], info: [String: TokenSession], since: Int64?, reading: Bool
  ) -> SessionTokensReport {
    let entries = rows.compactMap { id, rows in
      info[id].map { info in
        Entry(
          info: info, requests: rows.reduce(0) { $0 + $1.requests },
          usage: rows.reduce(TokenCounts()) { $0 + $1.usage }, rows: rows)
      }
    }
    return SessionTokensReport(
      since: since, reading: reading,
      sessions: entries.sorted { ($1.usage.output, $0.info.session) < ($0.usage.output, $1.info.session) })
  }

  /// The lines that `sb usage sessions` prints: a header, one line per session, and the total.
  public var table: [String] {
    func left(_ text: String, _ width: Int) -> String {
      String(text.prefix(width - 2)).padding(toLength: width, withPad: " ", startingAt: 0)
    }
    func right(_ text: String) -> String { String(repeating: " ", count: max(1, 15 - text.count)) + text }
    func line(_ name: String, _ pr: String, _ requests: Int, _ usage: TokenCounts, _ rows: [TokenRow]) -> String {
      let subagents = rows.filter(\.subagent).reduce(0) { $0 + $1.usage.output }
      let share = usage.output == 0 ? 0 : Int((Double(subagents) / Double(usage.output) * 100).rounded())
      return left(name, 34) + left(pr, 34)
        + [requests, usage.input, usage.output, usage.cacheRead, usage.cacheWrite].map { right(String($0)) }.joined()
        + right("\(share)%")
    }
    let header = ["requests", "input", "output", "cache read", "cache write", "subagent out"]
    return [left("session", 34) + left("PR", 34) + header.map(right).joined()]
      + sessions.map { s in
        let pr = s.info.pr.map { "\($0.repo)#\($0.number) \($0.state.rawValue.lowercased())" }
        return line(s.info.name, pr ?? "", s.requests, s.usage, s.rows)
      } + [
        line(
          "total", "", sessions.reduce(0) { $0 + $1.requests }, sessions.reduce(TokenCounts()) { $0 + $1.usage },
          sessions.flatMap(\.rows))
      ]
  }
}
