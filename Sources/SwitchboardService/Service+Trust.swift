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

  /// Records `trust_dialog` for each claude that shows the trust dialog,
  /// which opens a trust card. It checks a claude that runs with no hook
  /// since its launch, once per launch. While the open card can only be
  /// answered in the terminal, it checks again, because a wider pane shows a
  /// path that a narrow one wrapped. It captures the screens off the state
  /// queue.
  func noteTrustDialogs() {
    let due: [(id: String, pane: String, launch: Int64?, site: any SessionSite)] = queue.sync {
      entries.keys.sorted().compactMap { id in
        guard let e = entries[id], !e.facts.hookSinceLaunch,
          e.facts.trustLaunch != e.facts.lastLaunch || e.facts.trustCard?.trustNeedsTerminal == true,
          supports(.trustDialog, e.session), case .running = claudeState(id), let site = try? site(of: id)
        else { return nil }
        return (id, paneName(id, .claude), e.facts.lastLaunch, site)
      }
    }
    guard !due.isEmpty else { return }
    let screens = due.map { ($0, try? $0.site.screen($0.pane)) }
    queue.sync {
      for case (let s, let screen?) in screens {
        guard let f = entries[s.id]?.facts, f.lastLaunch == s.launch, !f.hookSinceLaunch,
          let cwd = entries[s.id]?.session.cwd,
          let trust = ClaudeScreen.dialog(screen).flatMap(ClaudeScreen.trustDialog),
          f.trustLaunch != s.launch || (f.trustCard?.trustNeedsTerminal == true && trust.repository != .unnamed)
        else { continue }
        // A dialog whose folder sbd can't read still opens a card, which names the session's folder.
        var data: [String: JSON] = ["folder": .string(trust.folder ?? cwd)]
        data["repository"] = trust.repository.recorded.map(JSON.string)
        data["prompt"] = f.lastLaunchPrompt.map(JSON.string)
        // A restart of sbd forgets `launchSent`. The card that this event replaces still holds the id.
        let kept = f.trustLaunch == s.launch ? f.trustCard?.input["sent"] : nil
        data["sent"] = entries[s.id]?.launchSent.map { .number(Double($0)) } ?? kept
        data["launch"] = s.launch.map { .number(Double($0)) }
        record(s.id, "trust_dialog", .object(data))
      }
    }
  }

  /// Ends a trust card whose claude exited at the dialog. The launch's prompt,
  /// which claude never read, goes back to the queue.
  func closeTrust(_ card: Card) {
    var data: [String: JSON] = ["card": .number(Double(card.id))]
    let sent = card.input["sent"]?.int.map(Int64.init)
    data["prompt"] = requeueLaunchPrompt(card.session, card.input["prompt"]?.string, sent: sent).map(JSON.string)
    record(card.session, "trust_closed", .object(data))
  }

  /// Puts a launch's prompt that claude never read at the front of the queue, so the next start delivers it before
  /// later messages. `sent` is the id of the prompt's `sent` event. The queued message keeps that event, so its
  /// paste keeps the send's details, such as `runHere`. It returns the prompt, or nil when there is none to queue.
  /// The caller records the prompt in an event. `SessionReplay` queues the event's text alone at the front, so a
  /// restart loses the `sent` event's `runHere` and author.
  func requeueLaunchPrompt(_ id: String, _ prompt: String?, sent: Int64?) -> String? {
    guard let prompt, !prompt.isEmpty,
      // A pause's hold put the prompt back already.
      entries[id]?.pending.contains(where: { $0.text == prompt && $0.sent?.data["resends"] != nil }) == false
    else { return nil }
    entries[id]?.pending.insert(QueuedMessage(text: prompt, sent: sentEvent(id, eventId: sent, text: prompt)), at: 0)
    return prompt
  }

  /// The session's `sent` event with the id `eventId` and the text `text`, or nil when the log no longer holds it.
  func sentEvent(_ id: String, eventId: Int64?, text: String) -> Event? {
    guard let eventId, let row = try? store.event(id: eventId), row.session == id, row.kind == "sent",
      row.data["text"]?.string == text
    else { return nil }
    return row
  }
}
