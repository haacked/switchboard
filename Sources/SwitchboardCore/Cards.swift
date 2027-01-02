import Foundation

/// A permission prompt or a question that the main session waits on, or a
/// group message, MCP servers, a script schedule, or a session on this Mac that it asked for, which the user can answer
/// without opening the session.
public struct Card: Codable, Equatable, Sendable, Identifiable {
  public enum Kind: String, Codable, Sendable {
    case permission
    case question
    /// A message to several sessions, which waits for the user to send or cancel it.
    case send
    /// Claude Code's workspace trust dialog, which shows before claude starts
    /// in a folder that its account does not trust.
    case trust
    /// MCP servers that a Manager conversation asked for, which wait for the user to allow or deny them.
    case mcp
    /// A script schedule that a session proposed, which waits for the user to allow or deny it.
    case script
    /// A session on this Mac that a session on a host asked for, which waits for the user to allow or deny it.
    case localStart
    /// Claude Code's dialog that asks which account continues a session that started under another, which shows
    /// as claude resumes it.
    case account
    /// Claude Code's dialog that asks which servers of the checkout's `.mcp.json` to enable, which shows before claude
    /// starts.
    case projectServers

    /// Whether the card is for a dialog that Claude Code shows as it starts, before it reads any prompt. sbd
    /// answers it by typing into the terminal, and a stop or an exit at the dialog ends the card.
    public var isStartupDialog: Bool { closedEvent != nil }

    /// The event that ends a startup dialog's card when claude exits at the dialog, or nil for another kind. With
    /// `left`, claude runs and the dialog left the screen after an answer in the terminal.
    public var closedEvent: String? {
      switch self {
      case .trust: "trust_closed"
      case .account: "account_closed"
      case .projectServers: "servers_closed"
      case .permission, .question, .send, .mcp, .script, .localStart: nil
      }
    }

    /// Whether a deny of the startup dialog's card exits claude.
    public var denyExits: Bool {
      switch self {
      case .trust, .account: true
      case .permission, .question, .send, .mcp, .script, .localStart, .projectServers: false
      }
    }

    /// Whether the card's prompt also shows as a dialog in claude's terminal. The other kinds show only in the app.
    public var hasTerminalDialog: Bool {
      switch self {
      case .permission, .question, .trust, .account, .projectServers: true
      case .send, .mcp, .script, .localStart: false
      }
    }
  }

  /// The id of the PermissionRequest event that opened the card.
  public var id: Int64
  public var session: String
  public var kind: Kind
  public var tool: String
  /// The tool call in words, or the first question.
  public var summary: String
  public var input: JSON
  /// An AskUserQuestion call's questions. A permission card has none.
  public var questions: [Question]
  /// Milliseconds since the epoch.
  public var since: Int64
  /// sbd denied the held request so that claude could stop. The answer goes
  /// to the session as a message.
  public var deferred: Bool
  /// The card's held request ended with no answer, while its dialog may still show. Claude Code's timeout, a restart
  /// of sbd, and a dropped link to the session's host end it. It is also true while sbd holds no request for a card that
  /// opened from a host's spool, until the hook arrives. sbd answers a `findable` card by typing into the terminal.
  public var hookClosed: Bool
  /// The message of a `send` card. Other kinds have none.
  public var send: GroupMessage?
  /// The request of an `mcp` card. Other kinds have none.
  public var mcpRequest: MCPServerRequest?
  /// The proposal of a `script` card. Other kinds have none. It lives on the heap, because sbd evaluates cards on
  /// server threads with small stacks.
  public var scriptProposal: Box<ScriptProposal>?
  /// The proposal of a `localStart` card. Other kinds have none. It lives on the heap for the same reason.
  public var localStart: Box<LocalStartProposal>?
  /// True once the user allowed a `localStart` card, while sbd starts its session.
  public var starting: Bool?
  /// The session's permission mode when the PermissionRequest arrived, such
  /// as `default` or `auto`.
  public var permissionMode: String?
  /// The session's cwd when the PermissionRequest arrived. A file tool's
  /// dialog shows its path relative to it.
  public var cwd: String?
  /// The PermissionRequest's `permission_suggestions`, which an always-allow
  /// sends back unchanged as `updatedPermissions`.
  public var permissionSuggestions: JSON?

  /// How long a PermissionRequest hook waits for its card's answer before
  /// Claude Code closes it.
  public static let holdSeconds = 86_400

  /// The payload key that marks a PermissionRequest that sbd handed back to the agent at once, as to Codex's
  /// reviewer in auto mode. Such a request opens no card and no prompt.
  public static let releasedKey = "sb_released"

  /// The key in a `sent` event that marks a message sbd stored while it couldn't read the session's host.
  public static let hostUnreadKey = "hostUnread"

  /// The message that a deferred question's hook answers with.
  public static let deferMessage =
    "Switchboard recorded your question and shows it to the user. End your turn now. The user's answer arrives in a later message."

  init(_ event: Event) {
    let call = Attention.call(event.data["tool_name"]?.string ?? "", event.data, event.t)
    self.init(
      decision: event, kind: call.tool == "AskUserQuestion" ? .question : .permission, tool: call.tool,
      summary: call.summary)
    input = call.input ?? [:]
    questions = kind == .question ? Question.parse(input) : []
    permissionMode = event.data["permission_mode"]?.string
    cwd = event.data["cwd"]?.string
    permissionSuggestions = event.data["permission_suggestions"].flatMap { $0 == .null ? nil : $0 }
  }

  /// The card that an event opens for a request that waits for the user's decision. It has no input, questions, or
  /// request. A caller that needs them sets them.
  init(decision event: Event, kind: Kind, tool: String, summary: String) {
    id = event.id
    session = event.session
    self.kind = kind
    self.tool = tool
    self.summary = summary
    input = [:]
    questions = []
    since = event.t
    deferred = false
    hookClosed = false
  }

  /// Whether an allow can also apply the extra. Auto mode needs a permission
  /// card from manual or acceptEdits mode, or a plan approval from plan mode,
  /// whose hook still waits. Always needs a permission card other than a plan
  /// approval whose hook still waits and whose suggestions
  /// `AlwaysAllow.describe` can describe.
  public func offers(_ extra: AllowExtra) -> Bool { refusal(extra) == nil }

  /// The extras that an allow of this card can apply.
  public var offeredExtras: [AllowExtra] { AllowExtra.allCases.filter(offers) }

  /// The refusal of the extra once the card's hook is gone.
  public func hookClosedRefusal(_ extra: AllowExtra) -> String {
    "card \(id)'s hook closed, so sbd can't \(extra.hookClosedVerb)"
  }

  /// Why an allow can't apply the extra, or nil when it can. `sessionName`, when given, names the session in
  /// the text.
  public func refusal(_ extra: AllowExtra, sessionName: String? = nil) -> String? {
    guard kind == .permission else { return "card \(id) isn't a permission prompt" }
    if hookClosed { return hookClosedRefusal(extra) }
    switch extra {
    case .autoMode:
      guard let mode = permissionMode else { return "card \(id)'s hook didn't report the permission mode" }
      if PermissionMode.offeringAutoMode.contains(mode) || (isPlanApproval && mode == PermissionMode.plan) {
        return nil
      }
      let named = sessionName.map { sessionMention(name: $0, id: session) } ?? session
      return mode == PermissionMode.auto ? "\(named) is already in auto mode" : "card \(id) came from \(mode) mode"
    case .always:
      if isPlanApproval { return "card \(id) approves a plan, which has no always-allow rule" }
      if permissionSuggestions == nil || permissionSuggestions == [] {
        return "card \(id)'s request offered no always-allow rule"
      }
      if AlwaysAllow.describe(permissionSuggestions) == nil {
        return "card \(id)'s always-allow rule is one Switchboard can't describe, so sbd won't apply it"
      }
      return nil
    }
  }

  /// Whether the card asks the user to approve a plan with ExitPlanMode.
  public var isPlanApproval: Bool { kind == .permission && tool == "ExitPlanMode" }

  /// The allow that the card's hook prints, and the mode that the allow leaves the session in. The mode is nil when the
  /// allow doesn't change it. The `answered` event records the mode, which keeps a resume before claude's next hook out
  /// of plan mode.
  ///
  /// Claude Code ignores an allow of ExitPlanMode without `updatedInput` and keeps its own dialog open. A plan
  /// approval therefore sends the call's input back unchanged. It switches the session to auto mode when `autoMode`
  /// is on, as Claude's own first option does. Without auto mode and without the auto mode extra, the session leaves
  /// plan mode in manual mode.
  public func allow(_ extra: AllowExtra?, autoMode: Bool) -> (decision: Decision, mode: String?) {
    guard isPlanApproval else {
      return (
        .allow(updatedInput: nil, permissions: extra.map(permissions) ?? []),
        extra == .autoMode ? PermissionMode.auto : nil
      )
    }
    let toAuto = extra == .autoMode || autoMode
    return (
      .allow(updatedInput: input, permissions: toAuto ? permissions(.autoMode) : []),
      toAuto ? PermissionMode.auto : PermissionMode.manual
    )
  }

  /// The permission updates that the hook's allow sends for the extra.
  public func permissions(_ extra: AllowExtra) -> [JSON] {
    switch extra {
    case .autoMode: [["type": "setMode", "mode": .string(PermissionMode.auto), "destination": "session"]]
    case .always: permissionSuggestions?.array ?? []
    }
  }

  /// What the card tells the user before they allow with the extra, or nil
  /// when the card can't say what the extra does.
  public func note(_ extra: AllowExtra) -> String? {
    switch extra {
    case .autoMode: PermissionMode.autoModeNote
    case .always: AlwaysAllow.describe(permissionSuggestions)
    }
  }

  /// Whether the card's dialog is open in the terminal. A deferred card's dialog closed when sbd deferred it.
  public var showsTerminalDialog: Bool { kind.hasTerminalDialog && !deferred }

  /// Whether the card stays when its turn ends or its hook goes away: a
  /// deferred question, a group message, an MCP server request, a script proposal, or a start on this Mac, which only
  /// a decision closes. A trust card or a new MCP servers card stays until
  /// claude starts, its dialog leaves, or the user answers the card. An account card stays until
  /// its dialog leaves.
  public var outlivesTurn: Bool {
    switch kind {
    case .send, .trust, .mcp, .script, .localStart, .account, .projectServers: true
    case .permission, .question: deferred
    }
  }

  /// Whether only the terminal can answer the card, because sbd can't read all of its dialog and holds no hook for it.
  public var needsTerminal: Bool {
    switch kind {
    case .trust: trustNeedsTerminal
    case .account: accountDialog?.canPick != true
    case .projectServers: serversDialog?.isComplete != true
    case .permission, .question: hookClosed && !deferred && !findable
    case .send, .mcp, .script, .localStart: false
    }
  }

  /// What the user does with the card, in the words of the session's attention reason.
  public var reason: String {
    switch kind {
    case .permission: "approve \(summary)"
    case .question: "answer: \(summary)"
    case .send: "confirm \(summary)"
    case .trust: "trust the folder \((summary as NSString).abbreviatingWithTildeInPath)"
    case .mcp: summary
    case .script: "approve a script: \(summary)"
    case .localStart: "approve a session on this Mac: \(summary)"
    case .account: "choose which account continues the session"
    case .projectServers: "enable or reject \(summary)"
    }
  }

  /// Whether sbd can find the card's dialog on the screen: a question's, a
  /// Bash command's, or an Edit, Write, or Read call's that `FileCall` can
  /// match. Claude Code 2.1.322's dialogs for other tools weren't captured.
  public var findable: Bool {
    switch kind {
    case .question: !marks.isEmpty
    case .permission:
      FileCall(self) != nil
        || tool == "Bash" && input["command"]?.string?.contains(where: { !$0.isWhitespace }) == true
    case .send, .trust, .mcp, .script, .localStart, .account, .projectServers: false
    }
  }

  /// The texts that identify a question card's dialog on the screen, each cut
  /// to 40 characters: each question's text and header. The dialog shows one
  /// question at a time and every header.
  public var marks: [String] {
    questions.flatMap { [$0.question] + ($0.header.map { [$0] } ?? []) }
      .map { String($0.trimmingCharacters(in: .whitespaces).prefix(40)) }.filter { !$0.isEmpty }
  }

  /// What the user approves: the command of a call that has one, or the tool's whole input as JSON. A plan call's is
  /// the whole input, because its box draws the plan in the command's place. The summary cuts both short.
  /// `otherInput` has the rest of a call with a command or a plan.
  public var details: String {
    if markdown == nil, let command = input["command"]?.string { return command }
    return input.prettyText
  }

  /// Claude's own description of the call, or nil when it gave none or a blank one.
  public var claudesDescription: String? {
    guard let text = input["description"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
    else { return nil }
    return text
  }

  /// The input that a card's box leaves out, as JSON, or nil when it leaves out none. The box shows the plan alone of
  /// a call that has one, and else the `command` alone of a call that has one. The result has no description that a
  /// card shows on its own line.
  public var otherInput: String? {
    let plan = markdown == nil ? nil : Self.markdownField(tool, planMode: planMode)
    guard let shown = plan ?? (input["command"]?.string == nil ? nil : "command"), var fields = input.object else {
      return nil
    }
    fields[shown] = nil
    if claudesDescription != nil { fields["description"] = nil }
    return fields.isEmpty ? nil : JSON.object(fields).prettyText
  }

  /// The plan that the call asks the user to approve, which the app draws as Markdown.
  public var markdown: String? { Self.markdown(tool: tool, input: input, planMode: planMode) }

  /// Whether the session was in plan mode when it asked.
  public var planMode: Bool { permissionMode == "plan" }

  /// The plan in the call's input: ExitPlanMode's `plan`, or the `content` of a Write of a `.md` file in plan
  /// mode, where that file is the session's plan. It is nil for every other call and when the field is missing,
  /// empty, or not a string.
  public static func markdown(tool: String, input: JSON, planMode: Bool) -> String? {
    guard let field = markdownField(tool, planMode: planMode), let text = input[field]?.string, !text.isEmpty else {
      return nil
    }
    if tool == "Write", input["file_path"]?.string?.lowercased().hasSuffix(".md") != true { return nil }
    return text
  }

  /// The input field that can hold a plan. Callers check it before they parse a large input.
  static func markdownField(_ tool: String, planMode: Bool) -> String? {
    switch tool {
    case "ExitPlanMode": "plan"
    case "Write" where planMode: "content"
    default: nil
    }
  }

  /// The card with the given id, or the session's only card. A session with
  /// several cards needs the id, so an answer never reaches the wrong one.
  public static func choose(_ number: Int?, from cards: [Card], session: String) throws -> Card {
    if let number {
      guard let card = cards.first(where: { $0.id == Int64(number) }) else {
        throw APIError("\(session) has no open card \(number)")
      }
      return card
    }
    guard let card = cards.first else { throw APIError("\(session) has no open permission prompt or question") }
    guard cards.count == 1 else {
      let ids = cards.map { String($0.id) }.joined(separator: ", ")
      throw APIError("\(session) has \(cards.count) open cards (\(ids)). Name one with --card")
    }
    return card
  }

  /// Whether a tool call is this card's. A question pairs by tool alone,
  /// because its answers change its input.
  func isCall(_ tool: String, _ input: JSON?) -> Bool {
    self.tool == tool && (kind == .question || self.input == input)
  }

  /// Each answer as the label it names, one per question. An answer names a
  /// label regardless of case. A multi-select answer names labels separated
  /// by commas. Text that names no label stays as typed.
  public func match(_ answers: [String]) throws -> [String] {
    guard answers.count == questions.count else {
      throw APIError("the card has \(questions.count) questions, and the answer has \(answers.count)")
    }
    return try zip(questions, answers).map { q, answer in
      let text = answer.trimmingCharacters(in: .whitespaces)
      guard !text.isEmpty else { throw APIError("answer \"\(q.question)\"") }
      func label(_ s: String) -> String {
        q.options.first { $0.label.caseInsensitiveCompare(s) == .orderedSame }?.label ?? s
      }
      guard q.multiSelect else { return label(text) }
      return text.split(separator: ",").map { label($0.trimmingCharacters(in: .whitespaces)) }.joined(separator: ", ")
    }
  }

  /// Allows the question with the answers in its input.
  public func decision(answers: [String]) -> Decision {
    var updated = input.object ?? [:]
    updated["answers"] = .object(Dictionary(zip(questions.map(\.question), answers.map(JSON.string))) { a, _ in a })
    return .allow(updatedInput: .object(updated))
  }

  /// The message that brings the answers to a session whose question was
  /// deferred.
  public func answerMessage(_ answers: [String]) -> String {
    zip(questions, answers).map { "Answer to your question \"\($0.question)\": \($1)" }.joined(separator: "\n")
  }
}

/// One question of an AskUserQuestion call.
public struct Question: Codable, Equatable, Sendable {
  public struct Option: Codable, Equatable, Sendable {
    public var label: String
    public var description: String?
  }

  public var question: String
  /// The short label that Claude Code shows in a chip above the question.
  public var header: String?
  public var options: [Option]
  public var multiSelect: Bool

  public init(question: String, header: String?, options: [Option], multiSelect: Bool) {
    self.question = question
    self.header = header
    self.options = options
    self.multiSelect = multiSelect
  }

  static func parse(_ input: JSON) -> [Question] {
    (input["questions"]?.array ?? []).compactMap { q in
      guard let text = q["question"]?.string else { return nil }
      let options = (q["options"]?.array ?? []).compactMap { o in
        o["label"]?.string.map { Option(label: $0, description: o["description"]?.string) }
      }
      return Question(
        question: text, header: q["header"]?.string, options: options, multiSelect: q["multiSelect"]?.bool ?? false)
    }
  }
}

/// A held PermissionRequest's answer.
public enum Decision: Equatable, Sendable {
  /// Claude Code applies `permissions`, such as a switch to auto mode, with the allow.
  case allow(updatedInput: JSON?, permissions: [JSON] = [])
  /// Claude reads the message and goes on. Without a message, the turn stops,
  /// as No does in the terminal.
  case deny(message: String?)

  /// What the hook prints for Claude Code.
  public var hookOutput: JSON {
    var decision: [String: JSON]
    switch self {
    case .allow(let input, let permissions):
      decision = ["behavior": "allow"]
      if let input { decision["updatedInput"] = input }
      if !permissions.isEmpty { decision["updatedPermissions"] = .array(permissions) }
    case .deny(let message?):
      decision = ["behavior": "deny", "message": .string(message)]
    case .deny(nil):
      decision = ["behavior": "deny", "interrupt": true]
    }
    return ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": .object(decision)]]
  }
}

extension Card {
  /// The card for Claude Code's trust dialog, from a `trust_dialog` event. Its
  /// summary and cwd are the folder that the dialog shows, or the session's
  /// folder when sbd can't read the dialog's. Its input holds the prompt that
  /// the launch carried, which Exit keeps for the next start, the id of the
  /// prompt's `sent` event, and the `repository` that `trustRepository` reads.
  init(trustDialog event: Event) {
    let folder = event.data["folder"]?.string ?? ""
    self.init(decision: event, kind: .trust, tool: "trust", summary: folder)
    var input: [String: JSON] = [:]
    if let prompt = event.data["prompt"]?.string {
      input["prompt"] = .string(prompt)
      if let sent = event.data["sent"], sent.int != nil { input["sent"] = sent }
    }
    if let repository = event.data["repository"]?.string { input["repository"] = .string(repository) }
    self.input = .object(input)
    cwd = folder
  }

  /// The repository that a trust card's Yes trusts.
  public var trustRepository: TrustDialog.Repository {
    kind == .trust ? .init(recorded: input["repository"]?.string) : .none
  }

  /// Whether only the terminal can answer this trust card, because sbd can't
  /// read what Yes trusts.
  public var trustNeedsTerminal: Bool { trustRepository == .unnamed }

  /// What a trust card says about the repository that Yes trusts. `format`
  /// writes the repository's path.
  public func trustNote(path format: (String) -> String = { $0 }) -> String? {
    switch trustRepository {
    case .none: nil
    case .named(let path):
      "Trust covers the whole repository at \(format(path)), including anything added there later."
    case .unnamed:
      "Switchboard can't read what Trust covers from the dialog. Answer it in the terminal."
    }
  }
}

/// Why a card left while Claude Code's prompt for it stayed open.
public enum CardGone: Codable, Equatable, Sendable {
  /// The card's hook closed, and sbd can't find its dialog on the screen.
  case unreadable
  /// `DialogWatch` saw the dialog leave without Yes or a pick.
  case dialogLeft
  /// The dialog of a card whose hook had closed left the screen. Without the
  /// hook, sbd can't tell Yes in the terminal from No or Escape.
  case dialogLeftAfterHookClosed
}

extension SessionFacts {
  /// The open card for Claude Code's trust dialog.
  public var trustCard: Card? { cards.first { $0.kind == .trust } }

  /// The open card for a dialog that Claude Code shows as it starts, as `Card.Kind.isStartupDialog` decides.
  public var startupDialogCard: Card? { cards.first { $0.kind.isStartupDialog } }

  /// Whether claude runs at a dialog that it shows as it starts, or at a startup screen that sbd can't read. A stop
  /// there would lose what the user has yet to answer.
  public var atStartupDialog: Bool { startupDialogCard != nil || startupScreen == .unread }

  /// Whether the session waits on a prompt that only the user can answer, as `Triage.hasBlockingPrompt` decides.
  public var hasBlockingPrompt: Bool {
    Triage.hasBlockingPrompt(cards: cards, openPrompt: openPermission != nil || openQuestion != nil)
  }

  /// Why the open prompt has no card, which the Inbox item says in its
  /// summary. It is nil while the session has a card or no open prompt.
  public var cardlessPromptReason: String? {
    guard cards.isEmpty, openPermission != nil || openQuestion != nil else { return nil }
    if openPermission?.tool == Attention.notificationPromptTool {
      return "Claude Code didn't send Switchboard this prompt's tool call, so Switchboard has no card for it. "
        + "Answer it in the terminal."
    }
    switch cardGone {
    case .unreadable:
      return "Claude Code stopped waiting on Switchboard for this prompt. That happens when sbd restarts, when the "
        + "request times out, or when the prompt is answered in the terminal. Switchboard can't read this tool's "
        + "dialog on the screen. If the dialog still shows, answer it in the terminal."
    case .dialogLeft:
      return "The dialog left the terminal without an answer from Switchboard, as No or Escape in the terminal does. "
        + "Open the Terminal to see where the session stands."
    case .dialogLeftAfterHookClosed:
      return "The dialog left the terminal after Claude Code stopped waiting on Switchboard, so Switchboard can't "
        + "tell whether it was allowed. Open the Terminal to see where the session stands."
    case nil:
      return "Switchboard has no card for this prompt. Answer it in the terminal."
    }
  }

  /// Whether the event answers an open card in a way that ends the main session's turn: an interrupt, or a denial
  /// with no message that does not continue the turn, as Claude Code's deny records. An answer to a startup dialog's
  /// card ends no turn. `Event.endsTurn` is false for the event.
  public func answerEndsTurn(_ event: Event) -> Bool {
    let d = event.data
    guard event.kind == "answered", let id = d["card"]?.int,
      let card = cards.first(where: { $0.id == Int64(id) }), !card.kind.isStartupDialog
    else { return false }
    if d["interrupted"]?.bool == true { return true }
    return d["behavior"]?.string == "deny" && d["message"]?.string == nil && d["continues"]?.bool != true
  }

  /// Opens, closes, and defers cards. The table in the answer cards plan
  /// lists what each event does.
  mutating func applyCards(_ event: Event, userPrompt: Bool) {
    // A cause explains only the prompt that lost its card.
    defer { if openPermission == nil && openQuestion == nil { cardGone = nil } }
    let d = event.data
    let tool = d["tool_name"]?.string ?? ""
    let card = d["card"]?.int.flatMap { id in cards.firstIndex { $0.id == Int64(id) } }
    switch event.kind {
    case "PermissionRequest" where !event.fromSubagent && d[Card.releasedKey] == nil:
      cards.append(Card(event))
      cardGone = nil
    case "send_pending":
      if let card = Card(groupMessage: event) { cards.append(card) }
    case "send_decided", "mcp_decided", "script_decided", "local_start_decided":
      let kinds: [String: Card.Kind] = [
        "send_decided": .send, "mcp_decided": .mcp, "script_decided": .script, "local_start_decided": .localStart,
      ]
      guard let card, cards[card].kind == kinds[event.kind] else { return }
      cards.remove(at: card)
    case "mcp_request":
      if let card = Card(mcpRequest: event) { cards.append(card) }
    case "script_proposed":
      if let card = Card(scriptProposal: event) { cards.append(card) }
    case "local_start_proposed":
      if let card = Card(localStart: event) { cards.append(card) }
    case "local_start_claimed":
      guard let card, cards[card].kind == .localStart else { return }
      cards[card].starting = true
    case "trust_closed":
      if d["left"]?.bool == true {
        // The dialog opens a card again when it shows again, as after a misread screen.
        trustLaunch = nil
      } else {
        exitedAtTrust = true
        noteLaunchEnd()
        promptOnItsWaySince = nil
      }
      if let card { cards.remove(at: card) }
    case "trust_dialog":
      trustLaunch = d["launch"]?.int.map(Int64.init)
      if trustCard?.trustNeedsTerminal == true { cards.removeAll { $0.kind == .trust } }
      if trustCard == nil { cards.append(Card(trustDialog: event)) }
    case "servers_dialog":
      serversRecord = Box(ServersLaunch(launch: d["launch"]?.int.map(Int64.init)))
      // The dialog follows the trust dialog, so an answer in the terminal closed that one.
      cards.removeAll { $0.kind == .trust || ($0.kind == .projectServers && $0.needsTerminal) }
      if serversCard == nil { cards.append(Card(serversDialog: event)) }
    case "servers_closed":
      if d["left"]?.bool == true {
        serversRecord = nil
      } else {
        serversRecord = Box(ServersLaunch(launch: serversLaunch, exited: true))
        noteLaunchEnd()
        promptOnItsWaySince = nil
      }
      if let card { cards.remove(at: card) }
    case "account_dialog":
      // sbd records the open card's dialog again when a resized pane draws another menu.
      if let open = cards.firstIndex(where: { $0.kind == .account }) {
        var input = cards[open].input.object ?? [:]
        input["items"] = d["items"]
        cards[open].input = .object(input)
      } else {
        cards.append(Card(accountDialog: event))
      }
    case "sent" where d["resends"] == nil:
      // The exit holds back a launch for the messages that waited at the dialog, not for a later one.
      exitedAtAccountDialog = false
      if launchEnd == .ended { launchEnd = .sentSince }
      if launchEnd == nil, d[Card.hostUnreadKey]?.bool == true { launchEnd = .sentUnread }
    case "account_closed":
      // A dialog that left the screen after an answer in the terminal moved no message to the queue.
      if d["left"]?.bool != true {
        noteLaunchEnd()
        // Exit in the terminal ends claude's session before the tick closes the card. A message that arrives
        // between the two did not wait at the dialog.
        exitedAtAccountDialog = launchEnd != .sentSince
        promptOnItsWaySince = nil
      }
      if let card { cards.remove(at: card) }
    case "SessionStart":
      // The account dialog shows after SessionStart, so its card stays.
      cards.removeAll { $0.kind == .trust || $0.kind == .projectServers }
    case "PostToolUse" where !event.fromSubagent, "PostToolUseFailure" where !event.fromSubagent:
      cards.removeAll { !$0.outlivesTurn && $0.isCall(tool, d["tool_input"]) }
    case "answered":
      let endsTurn = answerEndsTurn(event)
      guard let card else { return }
      let answered = cards.remove(at: card)
      // `Card.Kind.closedEvent` records an exit at a startup dialog.
      if answered.kind.isStartupDialog { return }
      closePrompt(answered)
      // Claude Code sends no hook after the Escape that sbd typed.
      if d["interrupted"]?.bool == true {
        endTurn()
        return
      }
      guard d["behavior"]?.string == "deny" else { return }
      // A denied call never runs, so no PostToolUse closes it.
      if let call = openCalls.first(where: { $0.value.agent == nil && answered.isCall($0.value.tool, $0.value.input) })
      {
        openCalls[call.key] = nil
      }
      if endsTurn {
        endTurn()
      } else if let running = runningTool, answered.isCall(running.tool, running.input) {
        runningTool = nil
      }
    case "deferred":
      guard let card else { return }
      cards[card].deferred = true
      closePrompt(cards[card])
    case "card_closed":
      // A hook that timed out closes too. Claude Code's dialog then stays
      // open, so the prompt stays open.
      guard let card else { return }
      closeHook(at: card)
    case "dialog_closed":
      // Only Yes or a pick leaves the hook open, so the call runs. No and
      // Escape leave the prompt open until the turn ends.
      guard let card else { return }
      let closed = cards.remove(at: card)
      if d["allowed"]?.bool == true {
        closePrompt(closed)
      } else {
        cardGone = closed.hookClosed ? .dialogLeftAfterHookClosed : .dialogLeft
      }
    case "Stop", "StopFailure", "SessionEnd", "stopped", "exited", "idle", "Interrupt",
      "Notification" where d["notification_type"]?.string == "idle_prompt":
      cards.removeAll { !$0.outlivesTurn }
    case "UserPromptSubmit":
      // Only the user's own prompt answers a deferred question. A main-session prompt shows that claude got past
      // the account dialog.
      cards.removeAll {
        !$0.outlivesTurn || (userPrompt && $0.deferred) || ($0.kind == .account && !event.fromSubagent)
      }
    default:
      break
    }
  }

  /// Marks the hook of the card at the index closed. A card that sbd can find
  /// on the screen stays until its dialog leaves. sbd answers it by typing.
  /// Any other card is removed.
  mutating func closeHook(at index: Int) {
    if cards[index].findable {
      cards[index].hookClosed = true
    } else {
      cards.remove(at: index)
      // A restart closes hooks outside `applyCards`, so this checks the open prompt itself.
      if openPermission != nil || openQuestion != nil { cardGone = .unreadable }
    }
  }

  /// Puts back a card that `closeHook` removed, in the order of the cards' events. `cardGone` stays, because it can
  /// explain the prompt of another card that `closeHook` removed.
  public mutating func reopen(_ card: Card) {
    cards.insert(card, at: cards.firstIndex { $0.id > card.id } ?? cards.endIndex)
  }

  /// Whether the event is a prompt that the user wrote, not a subagent's
  /// result, a message from another session, or a message that sbd sent on
  /// its own. A wait's outcome and the answer to a deferred card are sbd's
  /// own messages. This remembers each one from its `sent` event and forgets
  /// it when claude reports it. A `sent` event that resends an earlier one, as
  /// a pause's hold of an unread launch prompt does, adds nothing.
  mutating func isUserPrompt(_ event: Event) -> Bool {
    let text = event.data[event.kind == "sent" ? "text" : "prompt"]?.string ?? ""
    switch event.kind {
    case "sent" where event.data["by"]?.string == "sbd" && event.data["resends"] == nil:
      sbdMessages.append(text)
    case "UserPromptSubmit" where !Attention.isSubagentResult(text) && !Attention.isPeerMessage(text):
      guard
        let i = sbdMessages.firstIndex(of: text)
          ?? sbdMessages.firstIndex(of: PermissionMode.withoutPlanCommand(text))
      else { return true }
      sbdMessages.remove(at: i)
    default:
      break
    }
    return false
  }

  private mutating func closePrompt(_ card: Card) {
    if card.kind == .question {
      openQuestion = nil
    } else if let open = openPermission, card.isCall(open.tool, open.input) {
      openPermission = nil
    }
  }
}

extension StringProtocol {
  /// The text with each control character but tab shown as an escape, so
  /// that printed text can't move the cursor or erase what a terminal shows.
  public var printable: String {
    func escapes(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.generalCategory == .control && scalar != "\t" }
    guard unicodeScalars.contains(where: escapes) else { return String(self) }
    var scalars = String.UnicodeScalarView()
    scalars.reserveCapacity(utf8.count)
    for scalar in unicodeScalars {
      if escapes(scalar) {
        scalars.append(contentsOf: "\\u{\(String(scalar.value, radix: 16))}".unicodeScalars)
      } else {
        scalars.append(scalar)
      }
    }
    return String(scalars)
  }

  /// Each line of the text made `printable`, so newlines stay.
  public var printableLines: String {
    split(separator: "\n", omittingEmptySubsequences: false).map(\.printable).joined(separator: "\n")
  }
}
