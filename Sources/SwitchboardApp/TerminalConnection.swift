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
  /// connection opens it. Moving through the Sessions list therefore resumes no
  /// claude that it passes.
  static let stoppedRest: Duration = .milliseconds(800)
  /// The rest before opening a live session. sbd reads every process to
  /// answer an open. The terminal then attaches a tmux client. The rest is
  /// longer than the default key repeat interval of about 90 ms. A held arrow
  /// key therefore opens no session that it passes.
  static let liveRest: Duration = .milliseconds(150)
  static func rest(live: Bool) -> Duration { live ? liveRest : stoppedRest }
  static let retryWait: Duration = .seconds(1)
  /// sbd does not answer while it restarts, and its answer can take longer than the request's timeout while it
  /// reads a host. A request that got no answer is sent this many times, `retryWait` apart.
  static let quickTries = 10

  /// What a connection tells its owner as it goes: it starts the request after the rest, the terminals
  /// arrived, or a try failed. The activity log times the wait from these.
  struct Observer {
    var opening: () -> Void = {}
    var opened: () -> Void = {}
    var failed: (Error) -> Void = { _ in }
  }

  @Published private(set) var terminals: Terminals?
  @Published private(set) var error: String?
  /// Whether a run of `connect` is under way, from its rest to its last answer.
  @Published private(set) var asking = false
  /// A cancelled run ends when its request answers, which can be after the next run began.
  private var runs = 0
  /// The session whose open sbd answered with terminals. Later requests for it read the terminals without an open.
  private(set) var session: String?
  /// The session whose open sbd refused, until a connect of another session.
  private var refused: String?
  /// The session whose terminals arrived in a run that began while sbd prepared its host.
  private var arrivedPreparing: String?
  /// Opens the session, which resumes a stopped claude.
  private let request: Request
  /// Reads the terminals of a session that the connection already opened. It starts no claude.
  private let refresh: Request
  private let sleep: Sleep

  init(
    request: @escaping Request = { try Client().open($0) },
    refresh: @escaping Request = { try Client().terminals($0, launch: false) },
    sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
  ) {
    self.request = request
    self.refresh = refresh
    self.sleep = sleep
  }

  /// Forgets the terminals of a session whose panes ended with its worktree. A view that attached to them before sbd
  /// made the panes again would stay dead. `session` stays, so the next `connect` starts no claude that sbd stopped.
  func dropTerminals() {
    if terminals != nil { terminals = nil }
    if error != nil { error = nil }
  }

  /// Runs until sbd answers or the task is cancelled. It never asks again after an answer. The caller runs it again
  /// when the session's summary changes in a way that can change the answer: the link to its host connects or
  /// drops, or sbd finishes preparing its host.
  ///
  /// sbd's error ends the run at once. It stays as `error`, and the terminals from an earlier answer go, because the
  /// view shows terminals before an error. Only a request that sbd did not answer is sent again, `quickTries` times
  /// in all, and the terminals stay when none of them gets an answer.
  ///
  /// `linkUp` is false while sbd's link to the session's host is not connected. An open then asks sbd to start the
  /// host's stopped box, which is what the user asks for by showing the session. So only the first open of a
  /// session goes out while the link is down. A session that sbd already answered, with terminals or a refusal,
  /// asks nothing until the link is up, because another open would reset the schedule of the box's start and keep
  /// an idle box running.
  ///
  /// A session whose terminals arrived reads them again without an open, which would resume a claude that the user
  /// stopped while the view showed the session. Terminals from a new connection of the link differ from the old
  /// ones, so the view attaches again.
  ///
  /// `preparing` is the summary's field. sbd answers a request with terminals only after it prepared the host, so
  /// the run that follows the end of `preparing` asks nothing when the run before it got terminals. A read then
  /// could only fail and take those terminals away.
  ///
  /// Each run drops the error of the run before it, which sbd answered for a state that the summary has left.
  func connect(
    _ id: String, live: Bool, linkUp: Bool = true, preparing: Bool = false, observer: Observer = Observer()
  ) async {
    if refused != id { refused = nil }
    let settled = arrivedPreparing == id && !preparing && linkUp
    arrivedPreparing = nil
    if error != nil { error = nil }
    if settled || (!linkUp && (session == id || refused == id)) { return }
    runs += 1
    if !asking { asking = true }
    defer {
      runs -= 1
      if runs == 0 { asking = false }
    }
    try? await sleep(Self.rest(live: live))
    if Task.isCancelled { return }
    observer.opening()
    let read = session == id ? refresh : request
    // The panes of terminals on a host without a route would run the host's tmux paths on this Mac.
    let request: Request = { id in
      let terminals = try read(id)
      if let problem = terminals.routeProblem { throw APIError(problem) }
      return terminals
    }
    for tries in 1...Self.quickTries {
      let result = await Task.detached { Result { try request(id) } }.value
      if Task.isCancelled { return }
      switch result {
      case .success(let terminals):
        self.terminals = terminals
        session = id
        if preparing { arrivedPreparing = id }
        refused = nil
        error = nil
        observer.opened()
        return
      case .failure(let error) where error is SbdUnreachable || error is SbdUnanswered:
        self.error = "\(error)"
        observer.failed(error)
      case .failure(let error):
        terminals = nil
        if session != id { refused = id }
        self.error = "\(error)"
        observer.failed(error)
        return
      }
      if tries == Self.quickTries { return }
      try? await sleep(Self.retryWait)
      if Task.isCancelled { return }
    }
  }
}
