import Foundation

/// Reads the card that a session writes with `sb summary set`, or that the
/// model writes for a turn. Every field is text from the session, so this
/// only keeps it: an option names an action from a fixed set, and nothing in
/// the card runs.
public enum TriageCard {
  public static let summaryLines = 3
  public static let lineLength = 200
  public static let maxOptions = 6
  public static let maxCallouts = 5
  public static let labelLength = 80
  public static let messageLength = 2_000
  public static let bodyLength = 1_000

  /// The card, and a line for each part that it drops, which says why.
  public struct Cleaned: Equatable, Sendable {
    public var card: TriageSummary
    public var dropped: [String]
  }

  /// Options may name only the `actions`. An option without an action sends
  /// its message. A nil `kind` takes the kind from the options. The summary
  /// keeps its first `lines` lines. `pr` is the session's PR as the writer of
  /// the card may see it. The card keeps only the review calls on `pr`.
  public static func clean(
    _ raw: JSON, actions: [TriageAction] = TriageAction.writable, kind: TriageKind? = nil,
    lines maxLines: Int = summaryLines, now: Int64 = 0, pr: PullRequest? = nil
  ) throws -> Cleaned {
    guard raw.object != nil else { throw APIError("the summary is a JSON object") }
    let lines = (raw["summary"]?.string ?? "").split(whereSeparator: \.isNewline)
      .map { oneLine(String($0), max: lineLength) }.filter { !$0.isEmpty }
    guard let first = lines.first else { throw APIError("the summary needs a summary") }
    var dropped: [String] = []
    if lines.count > maxLines { dropped.append("lines after the first \(maxLines) of the summary") }
    var multiSelect = raw["multiSelect"]?.bool ?? false
    var options = keep(raw["options"], "option", max: maxOptions, &dropped) {
      let option = try option($0, actions: actions, now: now)
      if multiSelect, option.action != .send {
        throw APIError("a multiSelect card's options all send a message, and this one is \(option.action.rawValue)")
      }
      return option
    }
    let callouts = keep(raw["callouts"], "callout", max: maxCallouts, &dropped) { try callout($0) }
    var numbers = Set<Int>()
    var decisions = keep(raw["decisions"], "decision", max: TriageSummarizer.maxDecisions, &dropped) {
      let decision = try decision($0)
      guard numbers.insert(decision.number).inserted else {
        throw APIError("another decision has the number \(decision.number)")
      }
      return decision
    }
    // One decision makes no list, so the app would show none of its options. They become the card's options.
    if decisions.count == 1, options.isEmpty, actions.contains(.send) {
      let lone = decisions.removeFirst()
      multiSelect = multiSelect || lone.multiSelect
      options = lone.options.map {
        TriageOption(label: $0.label, detail: $0.detail, action: .send, message: $0.label, recommended: $0.recommended)
      }
    }
    let drafts = TriageDrafts.read(raw["drafts"], &dropped)
    let reviewCalls = ReviewCall.read(raw["reviewCalls"], pr: pr, &dropped)
    let card = TriageSummary(
      title: nonEmptyLine(raw["title"], max: Triage.titleLength) ?? oneLine(first, max: Triage.titleLength),
      kind: kind ?? (decisions.formList ? .decision : self.kind(for: options)),
      summary: lines.prefix(maxLines).joined(separator: "\n"), options: options, callouts: callouts,
      multiSelect: multiSelect, decisions: decisions, drafts: drafts, reviewCalls: reviewCalls)
    return Cleaned(card: card, dropped: dropped)
  }

  /// The first `max` elements of `list` that `parse` reads. Each element that
  /// fails or doesn't fit adds a line to `dropped`. A `list` that is present, not null, and not an array adds one line.
  static func keep<T>(
    _ list: JSON?, _ name: String, max: Int, _ dropped: inout [String], _ parse: (JSON) throws -> T
  ) -> [T] {
    if let list, list != .null, list.array == nil { dropped.append("\(name)s: it is not a list") }
    var kept: [T] = []
    for (i, value) in (list?.array ?? []).enumerated() {
      do {
        kept.append(try parse(value))
      } catch {
        dropped.append(droppedLine(name, label: value["label"]?.string, index: i, error))
      }
    }
    return cap(kept, name, max: max, &dropped)
  }

  /// The first `max` of `kept`. A cut adds a line to `dropped`.
  static func cap<T>(_ kept: [T], _ name: String, max: Int, _ dropped: inout [String]) -> [T] {
    guard kept.count > max else { return kept }
    dropped.append("\(name)s after the first \(max)")
    return Array(kept.prefix(max))
  }

  /// The line in `dropped` for the element at `index`, named by its label when it has one.
  static func droppedLine(_ name: String, label: String?, index: Int, _ error: Error) -> String {
    "\(name) \(label.map { "\"\(oneLine($0, max: 40))\"" } ?? "\(index + 1)"): \(error)"
  }

  /// A card with several options asks for a decision, and one with a single
  /// option asks for a yes. One without options is finished work to read.
  static func kind(for options: [TriageOption]) -> TriageKind {
    switch options.count {
    case 0: return .review
    case 1: return .approval
    default: return .decision
    }
  }

  static func option(_ raw: JSON, actions: [TriageAction], now: Int64) throws -> TriageOption {
    let label = try label(raw["label"])
    guard let name = (raw["action"] ?? .string(TriageAction.send.rawValue)).string else {
      throw APIError("its action is not text")
    }
    guard let action = TriageAction(rawValue: name), actions.contains(action) else {
      throw APIError("\"\(oneLine(name, max: 40))\" is not one of \(actions.map(\.rawValue).joined(separator: ", "))")
    }
    var option = TriageOption(
      label: label, detail: nonEmptyLine(raw["detail"], max: lineLength), action: action,
      recommended: raw["recommended"]?.bool ?? false)
    switch action {
    case .send:
      let message = String(
        (raw["message"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
          .prefix(messageLength))
      option.message = message.isEmpty ? label : message
    case .reply:
      option.placeholder = nonEmptyLine(raw["placeholder"], max: labelLength)
    case .wait:
      guard let value = raw["wait"], var wait = try? JSONCoding.convert(value, to: WaitRequest.self) else {
        throw APIError("a wait option needs a wait object, such as {\"kind\": \"ci\"}")
      }
      // The user's click sets the wait, so the session can't name its author.
      wait.by = nil
      // A session target is checked when the user clicks.
      let made = try wait.makeWait(id: "w", waiter: "", now: now) { Wait.SessionTarget(id: $0, name: $0) }
      if let action = made.action { throw armsAction(action.kind) }
      option.wait = wait
    case .pause:
      option.until = try text(raw["until"], "until").map(SlackThreadRef.requireLink)
      option.reason = try Pause.cleanReason(text(raw["reason"], "reason"))
    default:
      break
    }
    return option
  }

  /// An option's label. `sb choose` names an option by its label, so a label that names a review thread option
  /// would run the card's option in place of the one that Switchboard adds.
  static func label(_ raw: JSON?, missing: String = "it has no label") throws -> String {
    guard let label = nonEmptyLine(raw, max: labelLength) else { throw APIError(missing) }
    if Triage.namesReviewThreadOption(label) {
      throw APIError("\"\(label)\" is the label of an option that Switchboard adds to review threads")
    }
    return label
  }

  /// The refusal of a wait option that arms an action. The session or the model writes the option's label, which
  /// need not name the action. `choose` sets the wait from inside sbd, so sbd can't check who arms it.
  public static func armsAction(_ action: WaitAction.Kind) -> APIError {
    APIError(
      "a card's wait option can't take then \(action.rawValue), because only \(Manager.actionArmers) can arm an "
        + "action, with `sb wait`")
  }

  /// A decision keeps the reply's number, so `sb decide` names it as the
  /// reply does. Its options' labels differ, so a label names one option.
  static func decision(_ raw: JSON) throws -> PendingDecision {
    typealias D = PendingDecision
    guard let number = raw["number"]?.int, number > 0 else { throw APIError("it needs a number of 1 or more") }
    guard let header = nonEmptyLine(raw["header"], max: D.headerLength) else { throw APIError("it has no header") }
    guard let question = nonEmptyLine(raw["question"], max: D.questionLength) else {
      throw APIError("it has no question")
    }
    let context = String(
      (raw["context"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(D.contextLength))
    let options = try (raw["options"]?.array ?? []).map { raw -> D.Option in
      let label = try label(raw["label"], missing: "an option has no label")
      return D.Option(
        label: label, detail: nonEmptyLine(raw["detail"], max: D.detailLength),
        recommended: raw["recommended"]?.bool ?? false)
    }
    guard (D.minOptions...D.maxOptions).contains(options.count) else {
      throw APIError("it has \(options.count) options, and a decision has \(D.minOptions) to \(D.maxOptions)")
    }
    guard options.filter(\.recommended).count <= 1 else { throw APIError("it recommends more than one option") }
    guard Set(options.map { $0.label.lowercased() }).count == options.count else {
      throw APIError("two of its options have the same label")
    }
    return D(
      number: number, header: header, question: question, context: context.isEmpty ? nil : context,
      options: options, multiSelect: raw["multiSelect"]?.bool ?? false)
  }

  static func callout(_ raw: JSON) throws -> Callout {
    let name = raw["kind"]?.string ?? ""
    guard let kind = Callout.Kind(rawValue: name) else {
      throw APIError(
        "\"\(oneLine(name, max: 40))\" is not one of \(Callout.Kind.allCases.map(\.rawValue).joined(separator: ", "))")
    }
    guard let title = nonEmptyLine(raw["title"], max: labelLength) else { throw APIError("it has no title") }
    let body = String((raw["body"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(bodyLength))
    return Callout(kind: kind, title: title, body: body)
  }

  /// The whole text, or nil when it is absent, null, or blank. It refuses any other value.
  static func text(_ value: JSON?, _ name: String) throws -> String? {
    guard let value, value != .null else { return nil }
    guard let text = value.string else { throw APIError("its \(name) is not text") }
    return text.isBlank ? nil : text
  }

  /// The text on one line, cut to `max`, or nil when nothing remains.
  static func nonEmptyLine(_ value: JSON?, max: Int) -> String? {
    let text = oneLine(value?.string ?? "", max: max)
    return text.isEmpty ? nil : text
  }

  /// What `sb summary help` prints: how a session writes its card.
  public static var instructions: String { Prompts.text(.triageCard) }
}
