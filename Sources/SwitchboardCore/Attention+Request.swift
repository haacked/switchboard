import Foundation

/// The rule's Inbox item that the user answered with a message, as a
/// `request` event recorded it, and what the session did after it.
public struct InboxRequest: Codable, Equatable, Sendable, SeenVerdict {
  public static let event = "request"

  public var state: AttentionState
  public var reason: String
  public var head: String?
  /// The message that answered the item.
  public var message: String
  /// When the hold ends while work still runs. sbd stamps it from
  /// `recheckSeconds.requested`.
  public var until: Int64
  /// How long the hold waits after a turn ends before a stall ends it, so
  /// that the GitHub poller can read a push that the turn made.
  public var readMs: Int64
  /// When the `request` event was recorded. The event's time sets it, so the
  /// event's data leaves it out.
  public var at: Int64?
  /// When the last turn after the request ended.
  public var ended: Int64?
  /// When a turn that a background result started ended without starting new
  /// background work. The session had what it waited on and stopped.
  public var stalled: Int64?
  /// Whether the current turn got a background result.
  public var resultInTurn: Bool?
  /// Whether the current turn started a background job, a background
  /// subagent, or a Monitor.
  public var launchedInTurn: Bool?

  /// Whether claude's prompt is the request's message. A launch can put `/plan ` before the message, so the prompt
  /// may start with it.
  static func isPrompt(_ prompt: String, of message: String) -> Bool {
    [prompt, PermissionMode.withoutPlanCommand(prompt)].contains {
      $0 == message || (imageMarks(in: $0, after: message) ?? 0) > 0
    }
  }

  /// Whether claude's prompt is what a paste without images typed: `text`, or the `<pasted_content>` block that Claude
  /// Code puts around a long paste, with `text` and nothing else in it. It compares bytes, and ignores only ASCII white
  /// space at the end. It is false for a blank text, and for a text with `[Image #`, because the prompt of a paste with
  /// images can have the same bytes.
  public static func isPrompt(_ prompt: String, ofPaste text: String) -> Bool {
    let typed = withoutSpaceAtEnd(text.utf8)
    let prompt = withoutSpaceAtEnd(prompt.utf8)
    guard !typed.isEmpty, !text.contains("[Image #") else { return false }
    if prompt == typed { return true }
    let head = Array("\n\n<pasted_content id=\"".utf8)
    guard prompt.starts(with: head) else { return false }
    let id = prompt.dropFirst(head.count).prefix { $0 != UInt8(ascii: "\"") && $0 != UInt8(ascii: "\n") }
    let open = head + id + Array("\">\n".utf8)
    let close = Array("</pasted_content id=\"".utf8) + id + Array("\">".utf8)
    guard !id.isEmpty, prompt.count >= open.count + close.count, prompt.starts(with: open),
      prompt.suffix(close.count).elementsEqual(close)
    else { return false }
    return withoutSpaceAtEnd(prompt.dropFirst(open.count).dropLast(close.count)) == typed
  }

  private static func withoutSpaceAtEnd(_ bytes: some Sequence<UInt8>) -> ArraySlice<UInt8> {
    var bytes = ArraySlice(bytes)
    while let last = bytes.last, [0x20, 0x09, 0x0A, 0x0D].contains(last) { bytes.removeLast() }
    return bytes
  }

  /// How many `[Image #n]` marks follow `text` in the prompt. It is nil when the prompt does not start with `text`,
  /// or when anything but those marks and white space follows it. claude shows each attached image as such a mark
  /// after the text.
  private static func imageMarks(in prompt: String, after text: String) -> Int? {
    guard prompt.hasPrefix(text) else { return nil }
    let rest = prompt.dropFirst(text.count)
    guard rest.wholeMatch(of: #/(?:\s*\[Image #[0-9]+\])*\s*/#) != nil else { return nil }
    return rest.matches(of: #/\[Image #[0-9]+\]/#).count
  }

  public init(_ verdict: Verdict, _ facts: SessionFacts, message: String, until: Int64, readMs: Int64) {
    state = verdict.state
    reason = verdict.reason
    head = facts.pr?.headSha
    self.message = message
    self.until = until
    self.readMs = readMs
  }
}

extension SessionFacts {
  /// Folds the request and the turns after it. `turnEnded` is true when the
  /// event ended a running turn. A turn that got a background result and
  /// started no background work marks the request stalled. A prompt from the
  /// user other than the request's message clears the request, because the
  /// user then asked for something else.
  mutating func applyRequest(_ event: Event, userPrompt: Bool, turnEnded: Bool) {
    switch event.kind {
    case InboxRequest.event:
      request = try? JSONCoding.convert(event.data, to: InboxRequest.self)
      request?.at = event.t
    case "unack":
      request = nil
    case "UserPromptSubmit":
      let prompt = event.data["prompt"]?.string ?? ""
      if userPrompt, let message = request?.message, !InboxRequest.isPrompt(prompt, of: message) { request = nil }
      if Attention.isSubagentResult(prompt) { request?.resultInTurn = true }
    case "PreToolUse" where !event.fromSubagent:
      let tool = event.data["tool_name"]?.string
      if tool == "Monitor" || event.data["tool_input"]?["run_in_background"]?.bool == true {
        request?.launchedInTurn = true
      }
    default:
      break
    }
    guard turnEnded, var r = request else { return }
    r.ended = event.t
    if r.resultInTurn == true, r.launchedInTurn != true { r.stalled = r.stalled ?? event.t }
    r.resultInTurn = nil
    r.launchedInTurn = nil
    request = r
  }
}

extension Attention {
  /// The verdict while the session works on the user's request. A rule
  /// verdict that the request covers moves to Waiting until the session
  /// stalls, asks a question, or passes the request's `until`. A stall is a
  /// turn that got a background result and started no background work, or a
  /// turn end with no job or subagent left. A stall counts only `readMs`
  /// after its turn ended, because the poller may not have read a push yet.
  /// When the hold ends, the rule's reason says why. Unlike an
  /// acknowledgment, the hold is part of `evaluate`, so parent notices and
  /// every other rule of sbd's see Waiting while it lasts.
  ///
  /// A request can also cover a rule beside the reply's ask, in `also`. It holds the session the same way. When the
  /// hold ends, the reply keeps the lead, and that rule's reason says why.
  static func requested(_ verdict: Verdict, _ facts: SessionFacts, now: Int64) -> Verdict {
    guard let request = facts.request else { return verdict }
    if verdict.source == .rule, request.covers(verdict, facts) { return requested(verdict, request, facts, now: now) }
    guard let i = verdict.also.firstIndex(where: { request.covers($0, facts) }) else { return verdict }
    let rule = requested(verdict.also[i], request, facts, now: now)
    // A held rule's Waiting verdict replaces the whole verdict. A released rule goes back beside the reply's ask.
    guard !rule.requested else { return rule }
    var out = verdict
    out.also[i] = rule
    return out
  }

  /// The hold of `request` on `rule`: a Waiting verdict while the hold lasts, or else the rule with the reason that
  /// ended the hold.
  private static func requested(_ rule: Verdict, _ request: InboxRequest, _ facts: SessionFacts, now: Int64) -> Verdict
  {
    let asked = "you asked at \(Wait.formatTime(request.at ?? now))"
    func line(_ text: String) -> String { oneLine(text, max: 200) }
    func released(_ why: String) -> Verdict {
      var out = rule
      out.reason = line("\(rule.reason) (\(asked); \(why))")
      return out
    }
    func work() -> String {
      guard request.ended != nil else { return "waiting for it to start" }
      if request.stalled == nil, facts.jobs > 0 {
        return "\(facts.jobs) background job\(facts.jobs == 1 ? "" : "s") running"
      }
      if request.stalled == nil, facts.subagentsRunning(now: now) {
        return "\(facts.subagents.count) subagent\(facts.subagents.count == 1 ? "" : "s") running"
      }
      return "waiting for GitHub to read the PR"
    }
    if let ended = request.ended {
      if classify(facts.askReply ?? "").isQuestion { return released("it asked a question") }
      let idle = !facts.jobsRunning(now: now) && !facts.subagentsRunning(now: now)
      if let since = request.stalled ?? (idle ? ended : nil), now >= since + request.readMs {
        return released("the session stopped without doing it")
      }
    }
    // The time limit comes last, so a reason that a stall or a question released stays the same at `until` and an
    // acknowledgment of it still matches.
    if now >= request.until { return released("time to recheck") }
    return Verdict(state: .waiting, reason: line("\(asked): \(rule.reason); \(work())"), requested: true)
  }
}
