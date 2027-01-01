import Foundation

/// A Codex rollout: the JSONL transcript of one thread at
/// `$CODEX_HOME/sessions/YYYY/MM/DD/rollout-<local start time>-<thread id>.jsonl`. Each line is
/// `{timestamp, type, payload}`. Codex 0.161 writes a prompt as an `event_msg` `user_message` and a reply as an
/// `agent_message`. Codex 0.172 writes them as `item_completed` events whose item is a `UserMessage` or an
/// `AgentMessage`. Both end a turn with `task_complete`, whose `last_agent_message` is the turn's reply, or with
/// `turn_aborted` when the user interrupts it. The reader ignores every other line type. The static members read the
/// plan limits that Codex writes into the rollouts, and the limits that `codex app-server` reports.
public struct CodexRollout: Conversation {
  public let path: String
  public let machine: any Machine

  public init(path: String, machine: any Machine) {
    self.path = path
    self.machine = machine
  }

  /// The limits of the newest `token_count` event that carries
  /// `rate_limits`, and the time Codex wrote it in ms since the epoch.
  public struct Reading: Equatable, Sendable {
    public var limits: [UsageLimit]
    public var checked: Int64
  }

  /// What `sb usage` shows for a Codex account without a reading.
  public static let noReading = "no Codex limits seen yet; they appear after the account's next Codex turn"

  /// The newest reading in the home's newest day folder, or nil when it
  /// has none. Rollout names start with the local start time, so path order
  /// is age order. The reader walks that day's rollouts newest first and
  /// reads each from its end. It skips a compressed `.jsonl.zst` rollout,
  /// because Codex compresses only cold files. It throws when a rollout
  /// can't be read, because that rollout may hold limits.
  public static func rateLimits(home: String, on machine: any Machine) throws -> Reading? {
    guard let day = newestDay("\(home)/sessions", on: machine) else { return nil }
    let rollouts = machine.list(day).filter { isRollout($0) }.sorted(by: >)
    for name in rollouts {
      if let reading = try lastReading("\(day)/\(name)", on: machine) { return reading }
    }
    return nil
  }

  /// The newest YYYY/MM/DD folder under `sessions`, by name.
  private static func newestDay(_ sessions: String, on machine: any Machine) -> String? {
    var folder = sessions
    for _ in 0..<3 {
      guard let newest = machine.list(folder).filter({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }).max() else {
        return nil
      }
      folder += "/\(newest)"
    }
    return folder
  }

  /// The rollout's newest reading. A rollout that went away after the listing, as when Codex compressed it,
  /// has none.
  private static func lastReading(_ path: String, on machine: any Machine) throws -> Reading? {
    var reading: Reading?
    let read = Transcript.eachLineFromEnd(path, on: machine) { data, _ in
      reading = self.reading(data)
      return reading != nil
    }
    if !read, machine.exists(path) { throw APIError("can't read the Codex rollout \(path)") }
    return reading
  }

  private static let tokenCount = Data("token_count".utf8)

  /// The reading in one rollout line, or nil when the line is no complete
  /// `token_count` event with at least one limit window. It skips a line
  /// without the bytes `token_count` before the JSON decode.
  static func reading(_ data: Data) -> Reading? {
    guard data.range(of: tokenCount) != nil,
      let line = try? JSONCoding.decoder.decode(JSON.self, from: data), line["type"]?.string == "event_msg",
      let payload = line["payload"], payload["type"]?.string == "token_count",
      let checked = line["timestamp"]?.string.flatMap(Transcript.milliseconds),
      let limits = windows(
        payload["rate_limits"], percent: "used_percent", minutes: "window_minutes", resets: "resets_at")
    else { return nil }
    return Reading(limits: limits, checked: checked)
  }

  /// The limits in the result of `codex app-server`'s `account/rateLimits/read`, from `rateLimits`, or nil when
  /// it has no usable window.
  public static func liveLimits(_ result: JSON) -> [UsageLimit]? {
    windows(result["rateLimits"], percent: "usedPercent", minutes: "windowDurationMins", resets: "resetsAt")
  }

  /// The usable `primary` and `secondary` windows, whose numbers are under the given keys, or nil without any.
  private static func windows(_ limits: JSON?, percent: String, minutes: String, resets: String) -> [UsageLimit]? {
    let windows = ["primary", "secondary"].compactMap { limits?[$0] }.compactMap {
      limit(percent: $0[percent]?.double, minutes: $0[minutes]?.double, resets: $0[resets]?.double)
    }
    return windows.isEmpty ? nil : windows
  }

  /// The largest percent, window, and reset that a reading takes. A newer Codex could write a larger number in
  /// other units. Such a number would overflow a conversion to a whole number here or where `sb usage` prints it.
  private static let maxPercent = 10_000.0
  private static let maxWindowMinutes = 366.0 * 24 * 60
  private static let maxResetSeconds = 1e11

  /// One window, or nil when a number is missing or out of range. Codex reports the reset in seconds since the
  /// epoch. It drops a reset that is out of range and keeps the window.
  private static func limit(percent: Double?, minutes: Double?, resets: Double?) -> UsageLimit? {
    guard let percent, percent >= 0, percent <= maxPercent, let minutes, minutes > 0, minutes <= maxWindowMinutes
    else { return nil }
    let resets = resets.flatMap { $0 > 0 && $0 < maxResetSeconds ? Int64($0) * 1000 : nil }
    return UsageLimit(
      kind: isSession(minutes) ? "session" : "weekly_all", label: label(minutes: minutes), percent: percent,
      resetsAt: resets)
  }

  /// Whether a window of this many minutes is a `session` limit: 24 hours or less.
  private static func isSession(_ minutes: Double) -> Bool { minutes <= 24 * 60 }

  /// The window's length, such as "5-hour" or "Weekly".
  private static func label(minutes: Double) -> String {
    if minutes == 7 * 24 * 60 { return "Weekly" }
    let (unit, size) = isSession(minutes) ? ("hour", 60.0) : ("day", 24 * 60.0)
    let count = minutes / size
    return count == count.rounded() ? "\(Int(count))-\(unit)" : "\(Int(minutes))-minute"
  }
}

// MARK: The conversation

extension CodexRollout {
  /// The rollout of the thread in the home `account`, newest day folder first. `folders` lists the year and month
  /// folders. A thread id is never empty, because Codex makes one when its thread starts.
  public static func find(
    _ id: String, account: String, cwd: String, on machine: any Machine, folders: (String) -> [String]
  ) -> CodexRollout? {
    guard !id.isEmpty else { return nil }
    return withoutActuallyEscaping(folders) { folders in
      for day in days("\(account)/sessions", folders: folders) {
        if let name = machine.list(day).filter({ isFile($0, of: id) }).max() {
          return CodexRollout(path: "\(day)/\(name)", machine: machine)
        }
      }
      return nil
    }
  }

  public static func isFile(_ path: String, of id: String) -> Bool {
    isThreadId(id) && isRollout((path as NSString).lastPathComponent, thread: id)
  }

  public static func isThreadId(_ id: String) -> Bool { UUID(uuidString: id) != nil }

  /// Codex compresses a cold rollout to `.jsonl.zst`, which a resume still opens.
  public static func hasArchive(_ id: String, named: String?, account: String, on machine: any Machine) -> Bool {
    guard isThreadId(id) else { return false }
    if let named, isFile(named, of: id), machine.exists(named + ".zst") { return true }
    return days("\(account)/sessions", folders: machine.list).contains { day in
      machine.list(day).contains { thread(ofRollout: $0, ext: ".jsonl.zst") == id }
    }
  }

  /// Whether `name` names a rollout file, and with a `thread`, the rollout of that thread.
  static func isRollout(_ name: String, thread: String? = nil) -> Bool {
    guard let thread else { return name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") }
    return self.thread(ofRollout: name, ext: ".jsonl") == thread
  }

  /// The thread id in a rollout's name, as Codex parses it: `rollout-<local start time>-<thread id>` and `ext`.
  /// A reverted thread's rollout has its own id after the thread's, as `<thread id>_<rollout id>`.
  static func thread(ofRollout name: String, ext: String) -> String? {
    guard name.hasPrefix("rollout-"), name.hasSuffix(ext) else { return nil }
    let core = name.dropFirst("rollout-".count).dropLast(ext.count)
    let stamp = "YYYY-MM-DDTHH-MM-SS".count
    guard core.count > stamp, core.dropFirst(stamp).first == "-" else { return nil }
    let ids = core.dropFirst(stamp + 1).split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false)
    guard ids.allSatisfy({ isThreadId(String($0)) }) else { return nil }
    return ids.first.map(String.init)
  }

  /// The last reply is the newest `task_complete` that carries one, or the newest agent message.
  public func tail() -> TranscriptTail { follow(nil)?.tail ?? TranscriptTail() }

  /// What one read of the rollout's end found.
  public struct Followed: Equatable, Sendable {
    public var tail: TranscriptTail
    /// The rollout's size when the read started.
    public var size: UInt64
    /// The byte after the newline of the newest line that the read parsed, where the next line starts.
    var end: UInt64
    /// The newest line that ends a turn that a read reached.
    public var turnEnd: TurnEnd?
  }

  /// A `task_complete` or `turn_aborted` line: where it starts in the rollout, and when Codex wrote it.
  public struct TurnEnd: Equatable, Sendable {
    public var start: UInt64
    public var t: Int64?
  }

  /// The tail that `tail()` gives, read back only to the end of the newest line that `earlier` parsed. It returns
  /// `earlier` when the rollout's size is unchanged. It reads the whole rollout when there is no earlier read or
  /// the rollout shrank. It reads back past the newest reply until it finds the newest turn end, so a reply of the
  /// next turn does not hide the end of the turn before it. It is nil when the rollout can't be read.
  public func follow(_ earlier: Followed?) -> Followed? {
    guard let size = machine.size(path) else { return nil }
    if let earlier, earlier.size == size { return earlier }
    let base = earlier.flatMap { $0.size < size ? $0 : nil }
    var tail = base?.tail ?? TranscriptTail()
    var turnEnd: TurnEnd?
    let from = base?.end ?? 0
    var newest: Int64?
    var end: UInt64?
    var replied = false
    let read = Transcript.eachLineFromEnd(path, before: size, on: machine) { data, start in
      guard start >= from else { return true }
      if newest != nil, !Self.holds(data, any: Self.replyMarkers) { return false }
      guard let line = Self.line(data) else { return false }
      if end == nil { end = start + UInt64(data.count) + 1 }
      if newest == nil { newest = line.t }
      if turnEnd == nil, Self.endsTurn(line) { turnEnd = TurnEnd(start: start, t: line.t) }
      if !replied, let reply = Self.reply(line), !reply.isBlank {
        tail.lastReply = reply
        tail.lastReplyAt = line.t
        tail.hasReplies = true
        replied = true
      }
      return replied && turnEnd != nil
    }
    guard read else { return nil }
    if let newest { tail.lastActivity = newest }
    return Followed(tail: tail, size: size, end: end ?? from, turnEnd: turnEnd ?? base?.turnEnd)
  }

  public func messages(limit: Int, mark: SentMark?) -> [ChatMessage] {
    Transcript.messages(path, limit: limit, mark: mark, on: machine, parse: Self.message)
  }

  public func hasUserMessage(holding text: String, from offset: UInt64) -> Bool {
    Transcript.hasUserMessage(path, holding: text, from: offset, on: machine, whole: true, parse: Self.message)
  }

  /// A user message: its text, where its line starts in the rollout, and when Codex wrote it.
  public struct UserMessage: Equatable, Sendable {
    public var text: String
    public var start: UInt64
    public var t: Int64?

    public init(text: String, start: UInt64, t: Int64?) {
      self.text = text
      self.start = start
      self.t = t
    }
  }

  /// The user messages whose lines start at `offset` or later and before `end`, oldest first. It is nil when the
  /// rollout can't be read, or when the read gave fewer bytes than that range holds.
  public func userMessages(from offset: UInt64, before end: UInt64) -> [UserMessage]? {
    guard end > offset else { return [] }
    let count = Int(end - offset)
    guard let data = machine.read(path, from: offset, count: count), data.count == count else { return nil }
    var messages: [UserMessage] = []
    var start = data.startIndex
    while start < data.endIndex {
      let stop = data[start...].firstIndex(of: UInt8(ascii: "\n")) ?? data.endIndex
      if let m = Self.message(Data(data[start..<stop])), m.role == .user {
        messages.append(UserMessage(text: m.text, start: offset + UInt64(start - data.startIndex), t: m.t))
      }
      start = stop + 1
    }
    return messages
  }

  /// The steps are the agent's messages. Codex's tool calls carry no Claude tool name, so a tool call anchor
  /// matches nothing, and the answer is then the newest steps, unanchored.
  public func context(anchor: TranscriptAnchor, steps: Int) -> (steps: [TranscriptStep], anchored: Bool, more: Bool) {
    var newest: [TranscriptStep] = []
    var anchored: [TranscriptStep] = []
    var found = false
    var more = false
    let complete = Transcript.eachLineFromEnd(path, on: machine) { data, _ in
      guard let m = Self.message(data), m.role == .assistant else { return false }
      let step = TranscriptStep(kind: .text, text: m.text, t: m.t)
      if found {
        if anchored.count > steps {
          more = true
          return true
        }
        anchored.append(step)
        return false
      }
      if newest.count < steps { newest.append(step) } else { more = true }
      switch anchor {
      case .end: found = true
      case .reply(let reply): found = m.text.trimmingCharacters(in: .whitespacesAndNewlines) == reply
      case .toolCall, .unanchored: break
      }
      if found {
        anchored = [step]
        more = false
      }
      return false
    }
    if found { return (anchored.reversed(), true, more) }
    return complete ? (newest.reversed(), false, more) : ([], false, false)
  }

  public func hasPrompt(since: Int64, beforeReplyAt reply: Int64?) throws -> Bool {
    let markers = reply == nil ? Self.messageMarkers : Self.messageMarkers + Self.replyMarkers
    return try Transcript.hasPrompt(path, since: since, beforeReplyAt: reply, on: machine) { data in
      guard Self.holds(data, any: markers) else { return nil }
      guard let line = Self.line(data) else { throw APIError("can't read a line of the transcript \(path)") }
      if let text = Self.reply(line), !text.isBlank { return .reply(line.t) }
      let isPrompt =
        line.payload["type"]?.string == "user_message" || line.payload["item"]?["type"]?.string == "UserMessage"
      return line.type == "event_msg" && isPrompt ? .prompt(line.t) : nil
    }
  }

  /// Codex's context size is unread, because only chats show it and chats run on Claude.
  public func contextTokens() -> Int? { nil }

  /// Codex writes a tool call and its output as response items, and the messages as events.
  public static func entries(_ data: Data) -> [TranscriptText.Entry] {
    guard let line = line(data) else { return [] }
    if let message = message(line) { return [.message(message.role, message.text)] }
    guard line.type == "response_item" else { return [] }
    let p = line.payload
    switch p["type"]?.string {
    case "function_call", "custom_tool_call":
      return [.toolCall(p["name"]?.string ?? "tool", input: (p["arguments"] ?? p["input"])?.string ?? "")]
    case "function_call_output", "custom_tool_call_output":
      return p["output"].map { [.toolResult(TranscriptLine.Block.resultText($0))] } ?? []
    default: return []
    }
  }

  /// Codex lists no skills in its rollout, so the state stays as it is.
  public func skillListing(
    from offset: UInt64?, into state: inout SkillListing.State, saved: SkillListing.SavedWalk?
  ) -> Bool { true }

  /// One rollout line's type, payload, and time.
  private struct Line {
    var type: String?
    var payload: JSON
    var t: Int64?
  }

  private static func line(_ data: Data) -> Line? {
    guard let object = try? JSONCoding.decoder.decode(JSON.self, from: data), let payload = object["payload"] else {
      return nil
    }
    return Line(
      type: object["type"]?.string, payload: payload,
      t: object["timestamp"]?.string.flatMap(Transcript.milliseconds))
  }

  /// Bytes that a line with a reply or a turn's end holds, so a line without any of them needs no JSON decode.
  private static let replyMarkers = ["task_complete", "turn_aborted", "agent_message", "AgentMessage"].map {
    Data($0.utf8)
  }
  /// Bytes that a line with a prompt or a reply holds.
  private static let messageMarkers = ["user_message", "agent_message", "UserMessage", "AgentMessage"].map {
    Data($0.utf8)
  }

  private static func holds(_ data: Data, any markers: [Data]) -> Bool {
    markers.contains { data.range(of: $0) != nil }
  }

  private static func endsTurn(_ line: Line) -> Bool {
    line.type == "event_msg" && ["task_complete", "turn_aborted"].contains(line.payload["type"]?.string)
  }

  /// The reply that a `task_complete` line ends its turn with.
  private static func reply(_ line: Line) -> String? {
    guard endsTurn(line) else {
      return message(line).flatMap { $0.role == .assistant ? $0.text : nil }
    }
    return line.payload["last_agent_message"]?.string
  }

  /// The prompt or the reply in a line, in the forms of Codex 0.161 and 0.172.
  static func message(_ data: Data) -> ChatMessage? {
    holds(data, any: messageMarkers) ? line(data).flatMap(message) : nil
  }

  private static func message(_ line: Line) -> ChatMessage? {
    guard line.type == "event_msg" else { return nil }
    let p = line.payload
    let found: (ChatMessage.Role, String?)
    switch p["type"]?.string {
    case "user_message": found = (.user, p["message"]?.string)
    case "agent_message": found = (.assistant, p["message"]?.string)
    case "item_completed":
      let item = p["item"]
      let role: ChatMessage.Role
      switch item?["type"]?.string {
      case "UserMessage": role = .user
      case "AgentMessage": role = .assistant
      default: return nil
      }
      found = (role, item?["content"]?.array?.compactMap { $0["text"]?.string }.joined())
    default: return nil
    }
    guard let text = found.1, !text.isEmpty else { return nil }
    return ChatMessage(role: found.0, text: text, t: line.t)
  }

  /// The day folders under `sessions`, newest first. It lists a folder only when the walk reaches it.
  static func days(_ sessions: String, folders: @escaping (String) -> [String]) -> some Sequence<String> {
    func numbered(_ folder: String) -> [String] {
      folders(folder).filter { !$0.isEmpty && $0.allSatisfy(\.isNumber) }.sorted(by: >).map { "\(folder)/\($0)" }
    }
    return numbered(sessions).lazy.flatMap(numbered).flatMap(numbered)
  }
}

// MARK: The thread scan

extension CodexRollout {
  /// What the first line of a rollout says about its thread.
  public struct Meta: Equatable, Sendable {
    public var id: String
    public var path: String
    /// When the thread started, in ms since the epoch.
    public var started: Int64
    public var cwd: String
    /// True for a thread of the interactive CLI: `originator` `codex-tui` and `source` `cli`, with no parent.
    /// `codex exec`, the Desktop app, an IDE, and a subagent such as the approvals reviewer write other values.
    public var isTUI: Bool
  }

  /// The rollouts that earlier scans since one launch read, so that a later scan reads none of them again. A
  /// rollout's first line never changes once Codex wrote it.
  public struct ScanCache: Sendable {
    var threads: [String: Meta] = [:]
    /// The rollouts that hold no thread that started since the launch.
    var others: Set<String> = []

    public init() {}
  }

  /// The threads that started at `since` or later in the home's day folders from the local date of `since` to the
  /// local date of `now`. A rollout whose name says that it started more than a second before `since` is
  /// skipped unread. It reads only the rollouts that `cache` lacks, and adds each one whose first line is whole.
  public static func threads(
    home: String, since: Int64, now: Int64, on machine: any Machine, cache: inout ScanCache
  ) -> [Meta] {
    var found: [Meta] = []
    for day in dayFolders(home: home, from: since, to: now) {
      for name in machine.list(day) where isRollout(name) {
        let path = "\(day)/\(name)"
        if let meta = cache.threads[path] {
          found.append(meta)
          continue
        }
        if cache.others.contains(path) { continue }
        if let named = startTime(name), named < since - 1000 {
          cache.others.insert(path)
          continue
        }
        guard let first = firstLine(path, on: machine) else { continue }
        guard let meta = self.meta(first, path: path), meta.started >= since else {
          cache.others.insert(path)
          continue
        }
        cache.threads[path] = meta
        found.append(meta)
      }
    }
    return found
  }

  /// The `sessions/YYYY/MM/DD` folders of each local date from `from` to `to`.
  static func dayFolders(home: String, from: Int64, to: Int64) -> [String] {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    var day = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(from) / 1000))
    let last = Date(timeIntervalSince1970: Double(max(from, to)) / 1000)
    var folders: [String] = []
    while day <= last {
      let c = calendar.dateComponents([.year, .month, .day], from: day)
      folders.append(String(format: "%@/sessions/%04d/%02d/%02d", home, c.year ?? 0, c.month ?? 0, c.day ?? 0))
      guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
      day = next
    }
    return folders
  }

  /// The local start time in a rollout's name, `rollout-YYYY-MM-DDTHH-MM-SS-<id>.jsonl`, in ms since the epoch.
  static func startTime(_ name: String) -> Int64? {
    let stamp = name.dropFirst("rollout-".count).prefix("YYYY-MM-DDTHH-MM-SS".count)
    return nameStamp.date(from: String(stamp)).map { Int64($0.timeIntervalSince1970 * 1000) }
  }

  private static let nameStamp: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = .autoupdatingCurrent
    f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
    return f
  }()

  /// The rollout's first line, read in growing chunks up to 4 MB, because `session_meta` holds Codex's base
  /// instructions. A line longer than that comes back cut. It is nil while Codex has not finished the line, and
  /// when the rollout can't be read.
  static func firstLine(_ path: String, on machine: any Machine) -> Data? {
    var data = Data()
    var count = 1 << 14
    while true {
      guard let chunk = machine.read(path, from: UInt64(data.count), count: count) else { return nil }
      if let end = chunk.firstIndex(of: UInt8(ascii: "\n")) { return data + chunk[chunk.startIndex..<end] }
      data.append(chunk)
      if chunk.count < count { return nil }
      if data.count >= 1 << 22 { return data }
      count = data.count
    }
  }

  /// The thread that a `session_meta` line describes. Codex writes the thread's own id as `id`. A subagent's
  /// rollout names its parent thread in `session_id` and `parent_thread_id`.
  static func meta(_ data: Data, path: String) -> Meta? {
    guard let object = try? JSONCoding.decoder.decode(JSON.self, from: data), object["type"]?.string == "session_meta",
      let p = object["payload"], let id = p["id"]?.string, !id.isEmpty, let cwd = p["cwd"]?.string,
      let started = (p["timestamp"] ?? object["timestamp"])?.string.flatMap(Transcript.milliseconds)
    else { return nil }
    let parent = p["parent_thread_id"].flatMap { $0 == .null ? nil : $0 }
    let tui = p["originator"]?.string == "codex-tui" && p["source"]?.string == "cli" && parent == nil
    return Meta(id: id, path: path, started: started, cwd: cwd, isTUI: tui)
  }
}
