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
          input: Self.bounded(input_tokens), output: Self.bounded(output_tokens),
          cacheRead: Self.bounded(cache_read_input_tokens), cacheWrite: Self.bounded(cache_creation_input_tokens))
      }

      /// A transcript can hold any number, and a sum that overflows Int crashes sbd.
      private static func bounded(_ count: Int?) -> Int { min(max(count ?? 0, 0), 1_000_000_000) }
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
  /// 1970 up to 9999-12-31T00:00:00Z. SQLite's strftime gives null for a local time after the year 9999.
  private static let storableTimes: Range<Int64> = 0..<253_402_214_400_000

  /// The requests that the lines record, one for each line of a request, so a request can repeat. `subagentFile`
  /// says that the lines come from a subagent's transcript. `now` stands in for a missing or unstorable timestamp.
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
    let t = line.timestamp.flatMap(Transcript.milliseconds).flatMap { storableTimes.contains($0) ? $0 : nil } ?? now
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
    /// When the PR merged, or nil while it has not.
    public var merged: Int64?

    public init(_ pr: PullRequest) {
      number = pr.number
      url = pr.url
      repo = pr.repo
      state = pr.state
      merged = pr.state == .merged ? pr.endedAt : nil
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
  /// The times that the user acted to move the session on, oldest first.
  public var interventions: [Intervention]

  public init(
    _ session: Session, branch: String?, pr: PullRequest?, earlierPRs: [Int] = [], interventions: [Intervention] = [],
    removed: Int64? = nil
  ) {
    self.session = session.id
    name = session.name
    kind = session.kind
    cwd = session.cwd
    repo = session.repo
    self.branch = branch
    self.pr = pr.map(PR.init)
    self.earlierPRs = earlierPRs.isEmpty ? nil : earlierPRs
    created = session.created
    self.interventions = interventions
    self.removed = removed
  }
}

/// The API requests of a session and their tokens.
public struct TokenTotal: Equatable, Sendable {
  public var requests: Int
  public var usage: TokenCounts

  public init(requests: Int = 0, usage: TokenCounts = TokenCounts()) {
    self.requests = requests
    self.usage = usage
  }
}

/// What a session took over a span that starts at its creation.
public struct SessionCost: Codable, Equatable, Sendable {
  public var requests: Int
  public var usage: TokenCounts
  public var interventions: InterventionCounts

  public init(_ tokens: TokenTotal, _ interventions: [Intervention]) {
    requests = tokens.requests
    usage = tokens.usage
    self.interventions = InterventionCounts(interventions)
  }
}

extension TokenSession {
  /// When the session's PR merged, or nil when it has not merged or merged before the session was created.
  public var mergedAfterCreation: Int64? { pr?.merged.flatMap { $0 >= created ?? 0 ? $0 : nil } }

  /// What the session took until its PR merged, or nil when `mergedAfterCreation` is. `tokens` gives the session's
  /// total from its creation through a time.
  public func costToMerge(_ tokens: (_ through: Int64) throws -> TokenTotal) rethrows -> SessionCost? {
    try mergedAfterCreation.map { merged in SessionCost(try tokens(merged), interventions.filter { $0.t <= merged }) }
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
    /// The interventions at or after `since`.
    public var interventions: InterventionCounts
    public var rows: [TokenRow]
    /// What the session took from its creation until now, whatever `since` is.
    public var lifetime: SessionCost
    /// What the session took from its creation until its PR merged, whatever `since` is, or nil when the PR has not
    /// merged or merged before the session's creation.
    public var toMerge: SessionCost?
  }

  public var since: Int64?
  /// Whether sbd is still reading transcripts, so the totals can be too low.
  public var reading: Bool
  public var sessions: [Entry]

  /// `rows` holds each session's rows at or after `since` by its id, `lifetime` its total, and `toMerge` its
  /// `costToMerge`. A session has an entry when it has rows or an intervention at or after `since`.
  public static func build(
    _ rows: [String: [TokenRow]], lifetime: [String: TokenTotal], toMerge: [String: SessionCost],
    info: [String: TokenSession], since: Int64?, reading: Bool
  ) -> SessionTokensReport {
    let entries = info.compactMap { id, info -> Entry? in
      let rows = rows[id] ?? []
      let interventions = info.interventions.filter { $0.t >= since ?? 0 }
      guard !rows.isEmpty || !interventions.isEmpty else { return nil }
      return Entry(
        info: info, requests: rows.reduce(0) { $0 + $1.requests },
        usage: rows.reduce(TokenCounts()) { $0 + $1.usage }, interventions: InterventionCounts(interventions),
        rows: rows, lifetime: SessionCost(lifetime[id] ?? TokenTotal(), info.interventions),
        toMerge: toMerge[id])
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
    func line(
      _ name: String, pr: String, requests: Int, usage: TokenCounts, rows: [TokenRow], interventions: Int,
      toMerge: SessionCost?
    ) -> String {
      let subagents = rows.filter(\.subagent).reduce(0) { $0 + $1.usage.output }
      let share = usage.output == 0 ? 0 : Int((Double(subagents) / Double(usage.output) * 100).rounded())
      let mergeTokens: String = toMerge.map { String($0.usage.total) } ?? "-"
      let mergeInterventions: String = toMerge.map { String($0.interventions.total) } ?? "-"
      let columns: [String] = [
        String(requests), String(usage.input), String(usage.output), String(usage.cacheRead),
        String(usage.cacheWrite), "\(share)%", String(interventions), mergeTokens, mergeInterventions,
      ]
      return left(name, 34) + left(pr, 34) + columns.map(right).joined()
    }
    let header = [
      "requests", "input", "output", "cache read", "cache write", "subagent out", "interventions", "to merge",
      "merge interv.",
    ]
    let headerLine: String = left("session", 34) + left("PR", 34) + header.map(right).joined()
    let lines: [String] = sessions.map { s in
      let pr = s.info.pr.map { "\($0.repo)#\($0.number) \($0.state.rawValue.lowercased())" }
      return line(
        s.info.name, pr: pr ?? "", requests: s.requests, usage: s.usage, rows: s.rows,
        interventions: s.interventions.total, toMerge: s.toMerge)
    }
    let total: String = line(
      "total", pr: "", requests: sessions.reduce(0) { $0 + $1.requests },
      usage: sessions.reduce(TokenCounts()) { $0 + $1.usage }, rows: sessions.flatMap(\.rows),
      interventions: sessions.reduce(0) { $0 + $1.interventions.total }, toMerge: nil)
    return [headerLine] + lines + [total]
  }
}
