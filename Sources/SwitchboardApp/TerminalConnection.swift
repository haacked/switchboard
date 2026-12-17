import Foundation
import SwitchboardCore

/// A session view's connection to the session's two terminals. It opens the
/// session in sbd, which resumes a stopped claude and answers with the panes'
/// tmux targets.
@MainActor
final class TerminalConnection: ObservableObject {
  /// Asks sbd for a session's terminals. It blocks.
  typealias Request = @Sendable (String) throws -> Terminals
  typealias Sleep = @Sendable (Duration) async throws -> Void

  /// The selection rests this long on a stopped session before the
  /// connection opens it. Moving through the sidebar therefore resumes no
  /// claude that it passes.
  static let stoppedRest: Duration = .milliseconds(800)
  /// The rest before opening a live session. sbd reads every process to
  /// answer an open. The terminal then attaches a tmux client. The rest is
  /// longer than the default key repeat interval of about 90 ms. A held arrow
  /// key therefore opens no session that it passes.
  static let liveRest: Duration = .milliseconds(150)
  static let retryWait: Duration = .seconds(1)
  /// The request can fail while sbd restarts, so it retries for this many tries, `retryWait` apart.
  static let quickTries = 10
  /// The wait between the tries after `quickTries`.
  static let hostRetryWait: Duration = .seconds(5)
  /// The tries after `quickTries`. sbd gives up a host's checkout after 600 s, so later tries can't succeed. They
  /// would only keep the host's link in use, and Coder would never stop an idle box.
  static let hostTries = 120

  /// What a connection tells its owner as it goes: it starts the request after the rest, the terminals
  /// arrived, or a try failed. The activity log times the wait from these.
  struct Observer {
    var opening: () -> Void = {}
    var opened: () -> Void = {}
    var failed: (Error) -> Void = { _ in }
  }

  @Published private(set) var terminals: Terminals?
  @Published private(set) var error: String?
  /// The session that `terminals` belong to.
  private(set) var session: String?
  /// Opens the session, which resumes a stopped claude.
  private let request: Request
  /// Reads the terminals of a session that the connection already opened. It leaves a stopped claude stopped.
  private let refresh: Request
  private let sleep: Sleep

  init(
    request: @escaping Request = { try Client().open($0) },
    refresh: @escaping Request = { try Client().terminals($0) },
    sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
  ) {
    self.request = request
    self.refresh = refresh
    self.sleep = sleep
  }

  /// Runs until the terminals arrive, sbd answers a session on a host without a route, the tries run out, or the
  /// task is cancelled.
  ///
  /// `onHost` says that the session runs on a host. sbd refuses the terminals of a session on its own box while it
  /// checks out the branch, which can take longer than the first `quickTries`. Nothing in the session's summary
  /// marks the end of the checkout. So while `linkUp` is true, `hostTries` more tries follow, `hostRetryWait`
  /// apart, and the observer hears only the failures of the first `quickTries`.
  ///
  /// `linkUp` is false while sbd's link to the session's host is not connected. A session whose terminals arrived
  /// then asks sbd for nothing, because an open would start the host's stopped box. The caller runs `connect`
  /// again once the link connects. Terminals from a new connection of the link differ from the old ones, so the
  /// view attaches again.
  ///
  /// A session whose terminals arrived reads them again without an open, which would resume a claude that the user
  /// stopped while the view showed the session.
  func connect(
    _ id: String, live: Bool, linkUp: Bool = true, onHost: Bool = false, observer: Observer = Observer()
  ) async {
    if !linkUp && session == id { return }
    try? await sleep(live ? Self.liveRest : Self.stoppedRest)
    if Task.isCancelled { return }
    observer.opening()
    let request = session == id ? refresh : request
    var tries = 0
    while true {
      let result = await Task.detached { Result { try request(id) } }.value
      if Task.isCancelled { return }
      switch result {
      case .success(let terminals):
        if let problem = terminals.routeProblem {
          // The panes would run the host's tmux paths on this Mac, and another try gets the same answer. The view
          // shows terminals before an error, so the ones from an earlier answer go.
          self.terminals = nil
          self.error = problem
          observer.failed(APIError(problem))
          return
        }
        self.terminals = terminals
        session = id
        error = nil
        observer.opened()
        return
      case .failure(let error):
        self.error = "\(error)"
        if tries < Self.quickTries { observer.failed(error) }
      }
      tries += 1
      guard tries < Self.quickTries || (onHost && linkUp && tries < Self.quickTries + Self.hostTries) else { return }
      try? await sleep(tries < Self.quickTries ? Self.retryWait : Self.hostRetryWait)
      if Task.isCancelled { return }
    }
  }
}
