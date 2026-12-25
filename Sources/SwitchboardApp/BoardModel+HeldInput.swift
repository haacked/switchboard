import AppKit
import SwitchboardCore

/// What the holds of `BoardModel` need besides the state that a view shows, by session id.
struct HeldInputState {
  struct Pane {
    weak var view: PaddedTerminalView?
  }

  /// The number of the last request of each hold.
  var requests: [String: Int] = [:]
  /// It only grows, so a late reply never matches the request of a newer hold.
  var lastRequest = 0
  /// When sbd answered that it typed the text, which proves that claude runs, in ms.
  var typedAt: [String: Int64] = [:]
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
      provenLive: { [weak self] in self.map { $0.isProvenLive(id) || $0.showsDialog(id) } ?? false },
      take: { [weak self] in self?.takeInput($0, id) })
  }

  /// Names the pane that types what the user typed after sbd's last request. A pane shows one session at a time.
  func setClaudePane(_ view: PaddedTerminalView, for id: String) {
    heldState.panes = heldState.panes.filter { $0.value.view != nil && $0.value.view !== view }
    heldState.panes[id] = HeldInputState.Pane(view: view)
  }

  func holdsInput(_ id: String) -> Bool { heldInputs[id]?.captures ?? false }

  /// Whether claude runs, by sbd's last list or by a newer `typed`. A pane's `wake` can be older than both.
  private func isProvenLive(_ id: String) -> Bool {
    heldState.typedAt[id] != nil || allSessions.first { $0.id == id }?.live == true
  }

  /// Whether a claude that has not reported its start shows a dialog, such as the trust dialog. The user answers it in
  /// the terminal, so its keys must not start a hold.
  private func showsDialog(_ id: String) -> Bool {
    guard let s = allSessions.first(where: { $0.id == id }), s.claudePid != nil else { return false }
    return s.cards.contains { !$0.deferred && $0.kind.hasTerminalDialog }
  }

  private func takeInput(_ key: HeldInput.Key, _ id: String) {
    if heldInputs[id] != nil { return handleHeld(.key(key), id) }
    switch key {
    case .text, .paste: break
    case .newline, .delete, .cancel, .other, .click: return
    }
    if isProvenLive(id) { return replay([key], id) }
    if heldNotices[id] != nil { heldNotices[id] = nil }
    heldState.requests[id] = nil
    heldInputs[id] = HeldInput()
    handleHeld(.key(key), id)
    startHeldTimer(id)
    wake(id)
  }

  private func startHeldTimer(_ id: String) {
    heldState.timers[id]?.cancel()
    heldState.timers[id] = Task { [weak self] in
      while (try? await Task.sleep(for: Self.heldTick)) != nil, let self, heldInputs[id] != nil {
        handleHeld(.tick, id)
      }
    }
  }

  func handleHeld(_ event: HeldInput.Event, _ id: String) {
    guard let old = heldInputs[id] else { return }
    var held = old
    let composing = heldState.panes[id]?.view?.terminal.hasMarkedText() ?? false
    let effects = held.handle(event, now: nowMs(), composing: composing)
    // Assigning a @Published property redraws every view of the model, even for an equal value.
    if held != old { heldInputs[id] = held.captures ? held : nil }
    for effect in effects {
      switch effect {
      case .send(let text, let launch, let expires): sendHeld(text, launch: launch, expires: expires, id)
      case .replay(let keys): replay(keys, id)
      case .notice(let text):
        heldNotices[id] = text
        // Text that the user still composes belongs to the discarded text.
        heldState.panes[id]?.view?.terminal.dropMarkedText()
      }
    }
  }

  private func sendHeld(_ text: String, launch: Int64?, expires: Int64, _ id: String) {
    heldState.lastRequest += 1
    let request = heldState.lastRequest
    heldState.requests[id] = request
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
    guard heldState.requests[id] == request, heldInputs[id]?.awaitsReply == true else { return }
    var typed = false
    if case .reply(let reply) = event { typed = reply.outcome == .typed }
    if typed { heldState.typedAt[id] = nowMs() }
    handleHeld(event, id)
    if typed { refresh() }
  }

  private func replay(_ keys: [HeldInput.Key], _ id: String) {
    if keys == [.text("")] || heldState.panes[id]?.view?.replay(keys) == true { return }
    heldNotices[id] = "What you typed last was discarded, because the session's terminal wasn't ready."
  }

  /// Forgets the holds and notices of the sessions that are not in `list`, which sbd was asked for at `askedAt`. A
  /// list that is newer than a `typed` reply says itself whether claude runs.
  func dropStaleHeldInput(_ list: [SessionSummary], askedAt: Int64) {
    let ids = Set(list.map(\.id))
    heldState.typedAt = heldState.typedAt.filter { ids.contains($0.key) && askedAt <= $0.value }
    for id in Set(heldInputs.keys).union(heldNotices.keys).subtracting(ids) {
      heldInputs[id] = nil
      heldNotices[id] = nil
      heldState.requests[id] = nil
      heldState.timers[id]?.cancel()
      heldState.timers[id] = nil
    }
  }
}
