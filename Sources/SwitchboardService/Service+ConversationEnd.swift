import Foundation
import SwitchboardCore

/// Ending a Manager conversation, and the context size that suggests it.
/// `plans/end-manager-conversation.md` in the notes repo describes it.
extension Service {
  /// A serial queue keeps the reads in the order of their turns, so an older turn's slow read can't replace a newer
  /// turn's value.
  static let contextReads = DispatchQueue(label: "sbd.context")

  /// Reads the conversation's context size from its transcript off the state queue, then records a `context` event
  /// when the value changed. A read that finishes after a `/clear`, a compaction, a resume of another conversation,
  /// or the conversation's removal records nothing.
  func recordContext(_ id: String) {
    guard let e = entries[id] else { return }
    let findTranscript = transcriptFinder(id)
    let claudeSessionId = e.session.claudeSessionId
    let lastStart = e.facts.lastStart
    Self.contextReads.async { [self] in
      let tokens = findTranscript()?.contextTokens()
      queue.async { [self] in
        guard let now = entries[id], now.session.claudeSessionId == claudeSessionId,
          now.facts.lastStart == lastStart, now.facts.contextTokens != tokens
        else { return }
        record(id, "context", ["tokens": tokens.map { .number(Double($0)) } ?? .null])
      }
    }
  }

  // MARK: The end hint

  /// The end hint of a Manager conversation, or the Operator chat's offer of a new task. A conversation's spawned
  /// sessions are those that its events recorded and those whose parent it is, which includes a follow-up that it
  /// captured. `needsMe` is the session's `ChatMark.needsMe`. It runs on the state queue.
  func endHint(_ e: Entry, _ facts: SessionFacts, needsMe: Bool) -> EndHint? {
    let subject: EndHint.Subject
    let threshold: Int
    if e.session.kind == .operatorChat {
      subject = .task(facts.taskDone?.value)
      threshold = operatorChatSettings.hintTokens
    } else {
      let id = e.session.id
      let ids = facts.spawned.union(entries.filter { $0.value.session.parent == id }.keys)
      // A session that sbd holds but never tracked is not gone.
      let spawned = Dictionary(
        uniqueKeysWithValues: ids.map { child in (child, entries[child].map { $0.facts.lastState ?? .notStarted }) })
      subject = .conversation(spawned: spawned, hasOwnItems: !e.session.ownItems.isEmpty)
      threshold = config.conversationHintTokens
    }
    return EndHint.evaluate(
      subject, inTurnOrJob: facts.inTurnOrJob, messageOnItsWay: e.hasMessageOnItsWay, needsMe: needsMe,
      contextTokens: facts.contextTokens, threshold: threshold, dismissed: facts.endHintDismissed)
  }

  /// The `manager-hint` request, which answers the summary of the Manager conversation that `session` names. With
  /// `dismiss`, it first records the key of the hint that shows, which hides the hint until its key changes. Only the
  /// user dismisses a hint, as `isUser` decides. It runs on the state queue.
  func managerHint(_ args: JSON) throws -> JSON {
    let dismiss = args["dismiss"]?.bool == true
    if dismiss { try requireUser(args, "only you can dismiss a conversation's end hint, from the Switchboard app") }
    guard let ref = args["session"]?.string, !ref.isEmpty else { throw APIError("name a Manager conversation") }
    let id = try managerConversation(ref)
    if dismiss, let key = summary(id).endHint?.key {
      record(id, "end-hint-dismissed", ["key": .string(key)])
    }
    return try JSON(encoding: summary(id))
  }

  // MARK: Ending

  static let endCommand = "sb manager end"

  /// The command that ends the session: `sb chat <group> --end` for a chat whose group exists, else
  /// `sb manager end`, which also ends a chat whose group is gone. It runs on the state queue.
  func endCommand(of session: Session) -> String {
    guard let group = session.chat, groups[group] != nil else { return Self.endCommand }
    return "sb chat \(group) --end"
  }

  /// Refuses to remove a Manager conversation or a group chat while a message is queued for it or claude has not
  /// confirmed one, whatever its pause state, because no id names a message and the removal would drop it unseen.
  /// It also refuses while its own waits, its pause condition, or its schedules hold an id that `endingDrops[id]`
  /// does not name. A wait handed to the operator sits on the operator, so it never blocks. `removalEntry` and
  /// `forgetSession` both call it, because a wait, a pause, or a message can land while the panes stop. It runs
  /// on the state queue.
  static let conversationEndRefusal = "only you can end a conversation, from the Switchboard app"

  func refuseConversationRemoval(_ id: String) throws {
    guard let e = entries[id], e.session.kind.isUserConversation else { return }
    let session = e.session
    if e.hasMessageOnItsWay { throw messagesRefusal(e) }
    let drops = endingDrops[id] ?? []
    let own = session.ownItems
    let unnamed = own.filter { !drops.contains($0.id) }.map { "  \($0.id)  \($0.line)" }
    guard !unnamed.isEmpty else { return }
    let flags = own.map { "--drop \($0.id)" }.joined(separator: " ")
    throw APIError(
      "\(session.name) has waits or schedules of its own that removing it would drop:\n"
        + unnamed.joined(separator: "\n")
        + "\nTo end it and drop them, run: \(endCommand(of: session)) \(id) \(flags)")
  }

  /// The refusal for a conversation that holds messages, with the step that delivers them in its state.
  private func messagesRefusal(_ e: Entry) -> APIError {
    let id = e.session.id
    let lines =
      e.pending.map { "  \(oneLine($0.text))" }
      + Array(repeating: "  a message that claude has not confirmed yet", count: e.unconfirmedMessages)
    let count = lines.count
    let remedy =
      if e.session.pause != nil {
        "Resume it to deliver them first, with: sb resume \(id)"
      } else if claudeState(id) == .stopped {
        "Start it to deliver them first, with: sb open \(id)"
      } else {
        "They reach claude once it is ready for them. Try again then."
      }
    return APIError(
      "\(e.session.name) has \(count == 1 ? "1 message on its" : "\(count) messages on their") way to it "
        + "that removing it would drop:\n"
        + lines.joined(separator: "\n") + "\n" + remedy)
  }

  /// The `manager-end` request, which removes a Manager conversation or a group chat, and with `new` starts one of
  /// the same kind in its place, in the same group for a chat, with the same account, MCP servers, and pin. With
  /// `group`, `session` must name a chat of that group. `drop` names the conversation's own waits, pause condition, and
  /// schedules that the removal may drop. `resolve` and `by` pass to `rm`, which resolves the named to-dos under the
  /// same rules as a delete of a work session. Only the user ends a conversation, as `isUser` decides. It runs off the
  /// state queue, because `remove` does.
  func managerEnd(_ args: JSON, caller: Caller) throws -> JSON {
    try requireUser(args, Self.conversationEndRefusal)
    let ref = args["session"]?.string ?? ""
    guard !ref.isEmpty else { throw APIError("name a Manager conversation") }
    let drops = Set(args["drop"]?.array?.compactMap(\.string) ?? [])
    let ending = try queue.sync { () -> Ending in
      let id =
        try args["group"] == nil
        ? resolveSession(ref, noun: "Manager conversation") { $0.kind.isUserConversation || $0.kind == .operatorChat }
        : groupChat(ref, of: lookupGroup(args))
      try refuseOnOperatorChat(id, Self.operatorChatRemovalRefusal)
      // sbd checks the replacement's name before the removal, so a refused name never ends the conversation.
      if args["new"]?.bool == true { try refuseReservedName(args["name"]?.string) }
      let e = entries[id]!
      if e.facts.inTurnOrJob {
        throw APIError(
          "\(e.session.name) is in a turn or runs a background job. Wait for it to finish, or stop it with: sb stop \(id)"
        )
      }
      if let refusal = beingDeletedRefusal(id) { throw refusal }
      if endingDrops[id] != nil { throw APIError("\(mention(id)) is being deleted") }
      endingDrops[id] = drops
      return Ending(
        session: e.session, findTranscript: transcriptFinder(id),
        dropped: e.session.ownItems.map(\.id).filter(drops.contains))
    }
    let session = ending.session
    defer { queue.sync { endingDrops[session.id] = nil } }
    let transcript = ending.findTranscript()?.path
    var removal: [String: JSON] = ["session": .string(session.id)]
    for key in ["resolve", "by"] { removal[key] = args[key] }
    _ = try remove(.object(removal), caller: caller)
    var answer: [String: JSON] = [
      "ended": .string(session.id), "name": .string(session.name), "transcript": transcript.map(JSON.string) ?? .null,
      "claudeSessionId": .string(session.claudeSessionId),
      "handed": .array(queue.sync { handedOff(from: session.id)?.waits ?? [] }.map { .string($0.id) }),
      "dropped": .array(ending.dropped.map(JSON.string)),
    ]
    if args["new"]?.bool == true {
      do {
        answer["started"] = try JSON(encoding: startInPlace(of: session, name: args["name"]?.string))
      } catch {
        throw APIError(
          "Ended \(session.name), whose transcript is at \(transcript ?? "an unknown path"), "
            + "but can't start a new conversation: \(error)")
      }
    }
    return .object(answer)
  }

  /// What `managerEnd` reads on the state queue before the removal.
  struct Ending {
    var session: Session
    var findTranscript: () -> (any Conversation)?
    /// The ids of the conversation's own waits, pause condition, and schedules that `drop` names.
    var dropped: [String]
  }

  /// Starts an untitled conversation of the kind of `ended`, or one named `name`, with the account, MCP servers,
  /// and pin of `ended`. A chat starts in the group of `ended`, which must still exist. It runs off the state queue.
  /// The chat's guide is written on the state queue, so a description change can't land between the read of the
  /// group and the write.
  private func startInPlace(of ended: Session, name: String?) throws -> SessionSummary {
    let name = name.flatMap { $0.isEmpty ? nil : $0 }
    if ended.chat == nil { try ensureManagerFolder() }
    awaitMCPServers()
    return try queue.sync {
      if let group = ended.chat {
        guard let found = groups[group] else { throw APIError("the project \(group) was removed") }
        try ensureChatFolder(found)
      }
      let id = try createConversation(
        chat: ended.chat, name: name, prompt: nil, account: ended.claudeConfigDir, mcp: ended.mcp
      ).id
      if ended.pinned == true {
        try update(id) { $0.pinned = true }
        record(id, "pinned")
      }
      return summary(id)
    }
  }
}
