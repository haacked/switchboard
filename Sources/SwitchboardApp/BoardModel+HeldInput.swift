import AppKit
import SwitchboardCore

/// Text that sbd could not type into claude's prompt, for the user to copy. It can be a secret, so it stays in memory.
struct KeptText: Equatable {
  var text: String
  var reason: String
  /// How many holds handed back text, so that the card announces each one, also when the reason stays the same.
  var failures = 1
}

/// The input that stopped sessions' Claude panes hold, by session id. It is apart from `BoardModel`, because each held
/// key changes it and only the pane's overlay shows it.
@MainActor
final class HeldInputStore: ObservableObject {
  struct Pane {
    weak var view: PaddedTerminalView?
  }

  @Published var inputs: [String: HeldInput] = [:]
  /// What happened to a session's last held text when sbd did not simply type it.
  @Published var notices: [String: String] = [:]
  /// The text that each session's holds handed back, with the reason of the last one. Only the user or the session's
  /// removal clears it.
  @Published var kept: [String: KeptText] = [:]

  /// What the user typed straight into each session's running claude.
  var tails: [String: TypedTail] = [:]
  /// The number of each hold.
  var holds: [String: Int] = [:]
  var lastHold = 0
  /// How many times the user pressed Esc or Ctrl-C to discard held text in each session, also when sbd had typed the
  /// text by then. A file that the user dropped before such a key is not pasted after it.
  var discards: [String: Int] = [:]
  /// The number of the last request of each hold.
  var requests: [String: Int] = [:]
  /// It only grows, so a late reply never matches the request of a newer hold.
  var lastRequest = 0
  /// How many refreshes of the list of sessions have begun.
  var refreshes = 0
  /// The value of `refreshes` when sbd last answered a hold's request, or when the hold last asked for a list. A
  /// refresh that began later asked sbd after that.
  var repliedAt: [String: Int] = [:]
  /// The pane that shows the session.
  var panes: [String: Pane] = [:]
  var timers: [String: Task<Void, Never>] = [:]
}

/// The text that a stopped session's Claude pane takes before claude can read it. The app holds the text until sbd
/// types it into claude's prompt or the user cancels it. When sbd can't type it, the app keeps it for the user to copy.
/// The text can be a secret, so no log gets it.
extension BoardModel {
  private static let heldTick = Duration.milliseconds(100)

  func terminalCapture(for id: String) -> TerminalCapture {
    TerminalCapture(
      hold: { [weak self] in self?.held.holds[id] },
      discards: { [weak self] in self?.held.discards[id] ?? 0 },
      keysReachClaude: { [weak self] in
        self?.allSessions.first { $0.id == id }.map { $0.live || Self.showsDialog($0) } ?? false
      },
      showsStopped: { [weak self] in self?.allSessions.first { $0.id == id }?.showsStoppedClaude ?? false },
      take: { [weak self] in self?.takeInput($0, id) },
      passed: { [weak self] in self?.notePassed($0, id) })
  }

  /// Names the pane that shows the session. The hold reads and drops the text that an input method composes there. A
  /// pane shows one session at a time.
  func setClaudePane(_ view: PaddedTerminalView, for id: String) {
    guard held.panes[id]?.view !== view else { return }
    held.panes = held.panes.filter { $0.value.view != nil && $0.value.view !== view }
    held.panes[id] = HeldInputStore.Pane(view: view)
  }

  func holdsInput(_ id: String) -> Bool { held.inputs[id] != nil }

  /// Whether a claude shows a dialog in its terminal, such as the trust dialog before it reports its start. The user
  /// answers it in the terminal, so its keys must not start a hold.
  private static func showsDialog(_ s: SessionSummary) -> Bool {
    s.claudePid != nil && s.cards.contains(where: \.showsTerminalDialog)
  }

  /// The view calls this only for a hold or for a pane whose claude the last list shows stopped.
  private func takeInput(_ key: HeldInput.Key, _ id: String) {
    if holdsInput(id) { return handleHeld(.key(key), id) }
    switch key {
    case .text, .paste: break
    case .newline, .delete, .cancel, .other, .click: return
    }
    if held.notices[id] != nil { held.notices[id] = nil }
    // A pending insert reads the hold only when the model redraws the views.
    objectWillChange.send()
    // A start that already waits needs no `open`, and the pane shows at once why it waits.
    let queued = allSessions.first { $0.id == id }?.queuedSince
    held.inputs[id] = HeldInput(queued: queued)
    held.lastHold += 1
    held.holds[id] = held.lastHold
    handleHeld(.key(key), id)
    if queued == nil { wake(id) }
  }

  /// Runs the hold's timer, except while the hold waits for a queued start, which can take hours.
  private func updateHeldTimer(_ id: String) {
    guard let input = held.inputs[id], !input.isQueued else {
      held.timers.removeValue(forKey: id)?.cancel()
      return
    }
    guard held.timers[id] == nil else { return }
    held.timers[id] = Task { [weak self] in
      while (try? await Task.sleep(for: Self.heldTick)) != nil, let self, held.inputs[id] != nil {
        handleHeld(.tick, id)
      }
    }
  }

  func handleHeld(_ event: HeldInput.Event, _ id: String) {
    guard let old = held.inputs[id] else { return }
    var input = old
    let composing = held.panes[id]?.view?.terminal.hasMarkedText() ?? false
    let effects = input.handle(event, now: nowMs(), composing: composing)
    if !input.captures {
      objectWillChange.send()
      endHold(id)
    } else if input != old {
      // Assigning a `@Published` property redraws the overlay, even for an equal value.
      held.inputs[id] = input
    }
    updateHeldTimer(id)
    // Whether the pane may take the user's next keys depends on whether claude runs now.
    if input.isQuiet, !old.isQuiet { askForList(id) }
    // That notice would hide the text that the hold shows while it has some to type.
    if !input.isSettled, held.notices[id] == HeldInput.keyDidNothing { held.notices[id] = nil }
    for effect in effects {
      switch effect {
      case .send(let request): sendHeld(request, id)
      case .refresh: askForList(id)
      case .notice(let text): held.notices[id] = text
      // A file that the user dropped before the discard belongs to the discarded text.
      case .discarded: held.discards[id, default: 0] += 1
      case .dropComposed: held.panes[id]?.view?.terminal.dropMarkedText()
      case .keep(let text, let reason, let continues): keep(text, reason, continues: continues, id)
      }
    }
  }

  /// A list that the app asked for earlier says nothing about what the hold asks now.
  private func askForList(_ id: String) {
    held.repliedAt[id] = held.refreshes
    refresh()
  }

  /// Remembers a key that went straight to claude. Before claude reports its start, the keys answer a dialog.
  private func notePassed(_ key: HeldInput.Key, _ id: String) {
    guard allSessions.first(where: { $0.id == id })?.live == true else { return }
    held.tails[id, default: TypedTail()].append(key, now: nowMs())
  }

  /// Keeps what the user typed into the pane of a claude that had ended, for the user to copy. claude may have read
  /// some of it, so sbd doesn't type it again. Call it before `allSessions` takes `list`. A new `keysLostSince` says
  /// that a claude ended, and `live` can't, because a claude that started again since then makes it true.
  func keepLostInput(_ list: [SessionSummary]) {
    guard !held.tails.isEmpty else { return }
    let now = nowMs()
    var tails: [String: TypedTail] = [:]
    for s in list {
      guard var tail = held.tails[s.id] else { continue }
      tail.prune(now: now)
      if let since = s.keysLostSince, allSessions.first(where: { $0.id == s.id })?.keysLostSince != since {
        if let text = tail.text(since: since) { keep(text, Self.lostInput, continues: false, s.id) }
      } else if !tail.isEmpty {
        tails[s.id] = tail
      }
    }
    held.tails = tails
  }

  /// Forgets the typed text that is older than a tail keeps. A refresh that failed calls it, because no list arrives
  /// to do it and the text can be a secret.
  func pruneTypedTails() {
    let now = nowMs()
    held.tails = held.tails.compactMapValues { tail in
      var tail = tail
      tail.prune(now: now)
      return tail.isEmpty ? nil : tail
    }
  }

  private static let lostInput =
    "claude stopped while you typed, so this text may be lost. claude may have read some of it, so check before you "
    + "paste."

  private func keep(_ text: String, _ reason: String, continues: Bool, _ id: String) {
    guard var kept = held.kept[id] else {
      held.kept[id] = KeptText(text: text, reason: reason)
      return
    }
    if !continues {
      kept.text += "\n"
      kept.failures += 1
    }
    kept.text += text
    kept.reason = reason
    held.kept[id] = kept
  }

  func dismissKeptText(_ id: String) {
    held.kept[id] = nil
    handleHeld(.dismissed, id)
  }

  func dismissHeldNotice(_ id: String) {
    held.notices[id] = nil
    handleHeld(.dismissed, id)
  }

  private func endHold(_ id: String) {
    held.inputs[id] = nil
    held.holds[id] = nil
    held.requests[id] = nil
    held.repliedAt[id] = nil
    held.timers.removeValue(forKey: id)?.cancel()
  }

  private func sendHeld(_ request: HeldInput.Request, _ id: String) {
    held.lastRequest += 1
    let number = held.lastRequest
    held.requests[id] = number
    var args: [String: JSON] = ["session": .string(id), "expires": .number(Double(request.expires))]
    switch request.change {
    case .text(let text): args["text"] = .string(text)
    case .deletes(let count): args["deletes"] = .number(Double(count))
    }
    if let launch = request.launch { args["launch"] = .number(Double(launch)) }
    if let pane = request.pane { args["pane"] = .string(pane) }
    if let since = request.fromQueue { args["fromQueue"] = .number(Double(since)) }
    perform(
      "type-held", args, on: heldWork,
      then: { json in
        let reply = try? JSONCoding.convert(json, to: HeldText.Reply.self)
        self.heldReply(reply.map { .reply($0) } ?? .replyFailed(nil), to: number, id)
      },
      failed: { error in
        // Any other error leaves open whether sbd typed the text.
        self.heldReply(.replyFailed((error as? APIError)?.description), to: number, id)
      },
      refreshes: false)
  }

  /// Tells a hold that waits for `open` that sbd answered it.
  func heldOpened(queued: Int64?, _ id: String) {
    guard held.inputs[id]?.isOpening == true else { return }
    held.repliedAt[id] = held.refreshes
    handleHeld(.opened(queued: queued), id)
  }

  private func heldReply(_ event: HeldInput.Event, to request: Int, _ id: String) {
    guard held.requests[id] == request, held.inputs[id]?.awaitsReply == true else { return }
    held.repliedAt[id] = held.refreshes
    handleHeld(event, id)
  }

  /// Counts a refresh of the list of sessions as begun, and returns its number.
  func beginRefresh() -> Int {
    held.refreshes += 1
    return held.refreshes
  }

  /// Forgets the holds, notices, and kept text of the sessions that are not in `list`, and tells each other hold what
  /// the list shows. `began` is the number of the refresh that read the list. Only a refresh that began after sbd's last
  /// answer to a hold asked sbd after it, so an earlier one says nothing about the claude that got the text.
  func dropStaleHeldInput(_ list: [SessionSummary], began: Int) {
    guard !(held.inputs.isEmpty && held.notices.isEmpty && held.kept.isEmpty) else { return }
    let ids = Set(list.map(\.id))
    for id in Set(held.inputs.keys).union(held.notices.keys).union(held.kept.keys).subtracting(ids) {
      endHold(id)
      held.notices[id] = nil
      held.kept[id] = nil
    }
    for s in list where held.inputs[s.id] != nil && began > held.repliedAt[s.id] ?? 0 {
      handleHeld(
        .listed(live: s.live, dialog: Self.showsDialog(s), queued: s.queuedSince, launch: s.launch), s.id)
    }
  }
}
