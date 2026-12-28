import Foundation
import SwitchboardCore

/// Claude Code's workspace trust dialog. sbd trusts the folders it creates
/// for itself. It raises a card for the dialog in any other folder.
extension Service {
  /// Marks the session's folder trusted in the account that claude runs
  /// under, when sbd created the folder. Without it, claude stops at the
  /// trust dialog and reads no prompt. A Codex folder gets no Claude trust entry.
  func trustOwnFolder(_ id: String) {
    guard let session = entries[id]?.session, supports(.trustDialog, session),
      let folder = ClaudeTrust.ownFolder(session, home: home), case .local(let account) = claudeAccount(of: id)
    else { return }
    switch ClaudeTrust.trust(folder, account: account) {
    case .alreadyTrusted:
      break
    case .trusted(let key):
      record(
        id, "folder-trusted", ["folder": .string(folder), "key": .string(key), "account": .string(account.folder)])
    case .noConfig:
      logLine("\(id): no trust written for \(folder), because \(account.folder) has no .claude.json")
    case .refused(let reason):
      logLine("\(id): no trust written for \(folder): \(reason)")
    }
  }

  /// Reads the Claude pane of each claude that runs with no hook since its launch, and records the startup dialog that
  /// it shows, which opens a card, that the dialog of an open card left, or that sbd can't read the screen. It captures
  /// the screens off the state queue.
  /// A session whose rows it can't capture counts as blank, and its dialogs still open their cards.
  /// Claude can end after the read of the snapshot that shows it running, and tmux keeps the pane of an ended claude.
  /// So a count ends when that read began. The time that the tick's other checks and the captures take adds nothing.
  func noteStartupDialogs() {
    let screens = claudeScreens(rows: true) { e in
      !e.facts.hookSinceLaunch && supports(.promptBox, e.session)
    }
    guard !screens.isEmpty else { return }
    let readings = screens.map { s in s.rows.map { ClaudeScreen.startupReading(s.screen, rows: $0) } ?? .blank }
    queue.sync {
      for (s, reading) in zip(screens, readings) {
        guard let e = entries[s.id], e.facts.lastLaunch == s.launch, !e.facts.hookSinceLaunch else { continue }
        noteTrustDialog(s.id, e, screen: s.screen)
        noteServersDialog(s.id, e, screen: s.screen)
        // It comes before `noteStartupScreen`, so the check that closes the card can start the count that holds off a
        // stop.
        if reading != .blank, let rows = s.rows { noteStartupDialogLeft(s.id, screen: s.screen, rows: rows) }
        noteStartupScreen(s.id, reading, launch: s.launch, now: s.seen, captured: nowMs())
      }
    }
  }

  /// Records `trust_dialog` when the screen of the session's last launch shows the trust dialog. The dialog opens one
  /// card per launch, and another when it shows again after `noteStartupDialogLeft` closed the first. A card that only
  /// the terminal can answer gives way once sbd reads all of the dialog, because a larger pane can show text that a
  /// small one wrapped or cut.
  private func noteTrustDialog(_ id: String, _ e: Entry, screen: String) {
    let f = e.facts
    // The servers dialog follows the trust dialog, so a launch that showed it is past the trust dialog.
    guard supports(.trustDialog, e.session), f.serversLaunch != f.lastLaunch,
      let trust = ClaudeScreen.dialog(screen).flatMap(ClaudeScreen.trustDialog),
      f.trustLaunch != f.lastLaunch || (f.trustCard?.needsTerminal == true && trust.repository != .unnamed)
    else { return }
    var data = launchPromptData(id, f)
    // A dialog whose folder sbd can't read still opens a card, which names the session's folder.
    data["folder"] = .string(trust.folder ?? e.session.cwd)
    data["repository"] = trust.repository.recorded.map(JSON.string)
    record(id, "trust_dialog", .object(data))
  }

  /// Records `servers_dialog` when the screen of the session's last launch shows the new MCP servers dialog, by the
  /// rules of `noteTrustDialog`.
  private func noteServersDialog(_ id: String, _ e: Entry, screen: String) {
    let f = e.facts
    guard supports(.dialogTyping, e.session), let dialog = ClaudeScreen.serversDialog(screen),
      f.serversLaunch != f.lastLaunch || (f.serversCard?.needsTerminal == true && dialog.isComplete)
    else { return }
    var data = launchPromptData(id, f)
    data["count"] = dialog.count.map { .number(Double($0)) }
    data["servers"] = .array(dialog.servers.map(JSON.string))
    record(id, "servers_dialog", .object(data))
  }

  /// Closes the open trust or new MCP servers card, with `left` in its kind's `closedEvent`, at the second check in a
  /// row that shows claude past the dialog, as after an answer in the terminal. The caller passes only a screen
  /// that isn't blank, of a claude that still ran after the capture, because an exit at the dialog must put the launch's
  /// prompt back.
  private func noteStartupDialogLeft(_ id: String, screen: String, rows: String) {
    guard let f = entries[id]?.facts, let card = f.trustCard ?? f.serversCard, let event = card.kind.closedEvent
    else { return }
    let past = ClaudeScreen.isPastStartupDialog(card.kind, screen, rows: rows)
    guard entries[id]?.startupDialogs.check(card: card.id, shown: !past) == true else { return }
    record(id, event, ["card": .number(Double(card.id)), "left": true])
  }

  /// The launch fields of a startup dialog's event: the launch, its prompt, and the id of the prompt's `sent` event.
  /// `closeStartupDialog` reads the prompt and the `sent` id back from the card.
  func launchPromptData(_ id: String, _ f: SessionFacts) -> [String: JSON] {
    var data: [String: JSON] = [:]
    data["launch"] = f.lastLaunch.map { .number(Double($0)) }
    data["prompt"] = f.lastLaunchPrompt.map(JSON.string)
    data["sent"] = entries[id]?.launchSent.map { .number(Double($0)) }
    return data
  }

  /// Ends a startup dialog's card whose claude exited at the dialog with its kind's `closedEvent`. The launch's
  /// prompt, which claude never read, goes back to the queue.
  func closeStartupDialog(_ card: Card) {
    guard let event = card.kind.closedEvent else { return }
    var data: [String: JSON] = ["card": .number(Double(card.id))]
    let sent = card.input["sent"]?.int.map(Int64.init)
    if let message = requeueLaunchPrompt(card.session, card.input["prompt"]?.string, sent: sent) {
      data["prompt"] = .string(message.text)
      data["sent"] = message.sentField
    }
    record(card.session, event, .object(data))
  }

  /// Puts a launch's prompt that claude never read at the front of the queue, so the next start delivers it before
  /// later messages. `sent` is the id of the prompt's `sent` event. The queued message keeps that event, so its
  /// paste keeps the send's details, such as `runHere`. It returns the message, or nil when there is none to queue or
  /// `putBackPrompts` says that the prompt went back already. The caller records its text and its `sent` id in an event.
  /// `SessionReplay` queues it at the front from that event, and the event adds it to `putBackPrompts`.
  func requeueLaunchPrompt(_ id: String, _ prompt: String?, sent: Int64?) -> QueuedMessage? {
    guard let prompt, !prompt.isEmpty, entries[id]?.facts.putBackPrompts.contains(prompt) == false else { return nil }
    let message = QueuedMessage(text: prompt, sent: sentEvent(id, eventId: sent, text: prompt))
    entries[id]?.pending.insert(message, at: 0)
    return message
  }

  /// The session's `sent` event with the id `eventId` and the text `text`, or nil when the log no longer holds it.
  func sentEvent(_ id: String, eventId: Int64?, text: String) -> Event? {
    guard let eventId, let row = try? store.event(id: eventId), row.session == id, row.kind == "sent",
      row.data["text"]?.string == text
    else { return nil }
    return row
  }
}
