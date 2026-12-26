import AppKit
import SwitchboardCore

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

  /// The number of the last request of each hold.
  var requests: [String: Int] = [:]
  /// It only grows, so a late reply never matches the request of a newer hold.
  var lastRequest = 0
  /// When sbd saw claude's pane alive for a text that it typed, which proves that claude runs, in ms.
  var typedAt: [String: Int64] = [:]
  /// When the app asked sbd for the list of sessions that it applied last, in ms.
  var listedAt: Int64 = 0
  /// The pane that shows the session.
  var panes: [String: Pane] = [:]
  var timers: [String: Task<Void, Never>] = [:]
}

/// The text that a stopped session's Claude pane takes before claude can read it. The app holds the text until sbd
/// types it into claude's prompt, or discards it and says why. The text can be a secret, so no log gets it.
extension BoardModel {
  private static let heldTick = Duration.milliseconds(100)

  func terminalCapture(for id: String) -> TerminalCapture {
    TerminalCapture(
      captures: { [weak self] in self?.holdsInput(id) ?? false },
      keysReachClaude: { [weak self] in self.map { $0.isProvenLive(id) || $0.showsDialog(id) } ?? false },
      take: { [weak self] in self?.takeInput($0, id) })
  }

  /// Names the pane that types what the user typed after sbd's last request. A pane shows one session at a time.
  func setClaudePane(_ view: PaddedTerminalView, for id: String) {
    guard held.panes[id]?.view !== view else { return }
    held.panes = held.panes.filter { $0.value.view != nil && $0.value.view !== view }
    held.panes[id] = HeldInputStore.Pane(view: view)
  }

  func holdsInput(_ id: String) -> Bool { held.inputs[id] != nil }

  /// Whether claude runs, by sbd's last list or by a newer `typed`. A pane's `wake` can be older than both.
  private func isProvenLive(_ id: String) -> Bool {
    held.typedAt[id] != nil || allSessions.first { $0.id == id }?.live == true
  }

  /// Whether a claude that has not reported its start shows a dialog, such as the trust dialog. The user answers it in
  /// the terminal, so its keys must not start a hold.
  private func showsDialog(_ id: String) -> Bool {
    guard let s = allSessions.first(where: { $0.id == id }), s.claudePid != nil else { return false }
    return s.cards.contains(where: \.showsTerminalDialog)
  }

  private func takeInput(_ key: HeldInput.Key, _ id: String) {
    if holdsInput(id) { return handleHeld(.key(key), id) }
    switch key {
    case .text, .paste: break
    case .newline, .delete, .cancel, .other, .click: return
    }
    if isProvenLive(id) { return replay([key], id) }
    if held.notices[id] != nil { held.notices[id] = nil }
    // The pane's monitor and a pending insert read the hold only when the model redraws the views.
    objectWillChange.send()
    held.inputs[id] = HeldInput()
    handleHeld(.key(key), id)
    startHeldTimer(id)
    wake(id)
  }

  private func startHeldTimer(_ id: String) {
    held.timers[id]?.cancel()
    held.timers[id] = Task { [weak self] in
      while (try? await Task.sleep(for: Self.heldTick)) != nil, let self, held.inputs[id] != nil {
        handleHeld(.tick, id)
      }
    }
  }

  /// `replays` says whether the keys after a request may go to the terminal.
  func handleHeld(_ event: HeldInput.Event, _ id: String, replays: Bool = true) {
    guard let old = held.inputs[id] else { return }
    var input = old
    let composing = held.panes[id]?.view?.terminal.hasMarkedText() ?? false
    let effects = input.handle(event, now: nowMs(), composing: composing)
    if !input.captures {
      objectWillChange.send()
      endHold(id)
      // Text that the user began to compose while the hold swallowed the keys belongs to the discarded text.
      if old.isQuiet { held.panes[id]?.view?.terminal.dropMarkedText() }
    } else if input != old {
      // Assigning a `@Published` property redraws the overlay, even for an equal value.
      held.inputs[id] = input
    }
    for effect in effects {
      switch effect {
      case .send(let text, let launch, let expires): sendHeld(text, launch: launch, expires: expires, id)
      case .replay(let keys):
        if replays {
          replay(keys, id)
        } else {
          held.notices[id] =
            "What you typed after the text was discarded, because the app can't tell that the same claude still runs."
        }
      case .notice(let text):
        held.notices[id] = text
        // Text that the user still composes belongs to the discarded text.
        held.panes[id]?.view?.terminal.dropMarkedText()
      }
    }
  }

  private func endHold(_ id: String) {
    held.inputs[id] = nil
    held.requests[id] = nil
    held.timers.removeValue(forKey: id)?.cancel()
  }

  private func sendHeld(_ text: String, launch: Int64?, expires: Int64, _ id: String) {
    held.lastRequest += 1
    let request = held.lastRequest
    held.requests[id] = request
    var args: [String: JSON] = [
      "session": .string(id), "text": .string(text), "expires": .number(Double(expires)),
    ]
    if let launch { args["launch"] = .number(Double(launch)) }
    perform(
      "type-held", args, on: heldWork,
      then: { json in
        let reply = try? JSONCoding.convert(json, to: HeldText.Reply.self)
        self.heldReply(reply.map { .reply($0) } ?? .replyFailed(nil), to: request, id)
      },
      failed: { error in
        // Any other error leaves open whether sbd typed the text.
        self.heldReply(.replyFailed((error as? APIError)?.description), to: request, id)
      },
      refreshes: false)
  }

  private func heldReply(_ event: HeldInput.Event, to request: Int, _ id: String) {
    guard held.requests[id] == request, held.inputs[id]?.awaitsReply == true else { return }
    var typed = false
    var replays = true
    if case .reply(let reply) = event, reply.outcome == .typed {
      typed = true
      // A list that the app asked for after sbd's check says itself whether claude runs, and which claude.
      if let at = reply.at, at >= held.listedAt {
        held.typedAt[id] = at
      } else {
        let listed = allSessions.first { $0.id == id }
        replays = listed?.live == true && reply.pid != nil && listed?.claudePid == reply.pid
      }
    }
    handleHeld(event, id, replays: replays)
    if typed { refresh() }
  }

  private func replay(_ keys: [HeldInput.Key], _ id: String) {
    if keys == [.text("")] || held.panes[id]?.view?.replay(keys) == true { return }
    held.notices[id] = "What you typed last was discarded, because the session's terminal wasn't ready."
  }

  /// Forgets the holds and notices of the sessions that are not in `list`, which sbd was asked for at `askedAt`. A
  /// list that is newer than a `typed` reply says itself whether claude runs.
  func dropStaleHeldInput(_ list: [SessionSummary], askedAt: Int64) {
    held.listedAt = askedAt
    guard !(held.inputs.isEmpty && held.notices.isEmpty && held.typedAt.isEmpty) else { return }
    let ids = Set(list.map(\.id))
    held.typedAt = held.typedAt.filter { ids.contains($0.key) && askedAt <= $0.value }
    for id in Set(held.inputs.keys).union(held.notices.keys).subtracting(ids) {
      endHold(id)
      held.notices[id] = nil
    }
  }
}
