import AppKit
import SwitchboardCore

/// The app's side of the opt-in activity log. Events wait in `buffer` and go to sbd in one request every 5 s.
/// sbd stores only the events that `ActivityKinds` accepts, and none while the log is off.
struct ActivityState {
  /// nil until the app reads the switch from sbd. Events wait in the buffer until then.
  var enabled: Bool?
  var buffer: [ActivityEvent] = []
  var lastFlush = Date.distantPast
  var flushing = false
  /// How the navigation in progress started, when a command, Back, Forward, Recent Places, search, or a
  /// notification started it.
  var navVia: String?
  /// The place that the last `nav` event recorded.
  var place: ActivityPlace?
  /// A place that hasn't stayed on screen for `settleMs` yet.
  var pendingNav: PendingNav?
  /// Counts up with each pending place, so an old settle timer can't settle a newer place.
  var navTokens = 0
  /// The timer that settles `pendingNav`. A newer navigation cancels it.
  var settleTimer: Task<Void, Never>?
  var terminalWaits: [String: TerminalWait] = [:]
  /// Whether the app was active with its main window open at the last `noteFront`, or nil before the first one.
  var front: Bool?
  /// The item and the pane that the Inbox shows, and since when. `recorded` says whether an `inbox.shown` event
  /// names them.
  var inboxShown: InboxShown?

  struct InboxShown {
    var session: String
    var ref: String
    var terminal: Bool
    var t: Int64
    var recorded = false
  }

  struct PendingNav {
    var place: ActivityPlace
    var via: String
    var t: Int64
    var token: Int
  }

  struct TerminalWait {
    var start: Int64
    var wasLive: Bool
    var attached = false
    var live: Bool
    /// The loop that asks sbd whether claude is live. Ending the wait cancels it.
    var poll: Task<Void, Never>?
  }

  static let bufferCap = 500
  static let flushEvery: TimeInterval = 5
}

/// A place as the activity log names it: its kind, and the session for a session place.
struct ActivityPlace: Equatable {
  var kind: String
  var session: String?

  /// Places with a session are the same when their session is. A session that a refresh hasn't listed yet
  /// reads as `session`, and the next refresh can show it is the Manager or a chat.
  func isSame(as other: ActivityPlace) -> Bool {
    session != nil || other.session != nil ? session == other.session : kind == other.kind
  }
}

extension BoardModel {
  /// A place counts once it stays on screen this long, so arrowing through the Sessions list records only where the
  /// user stopped.
  static let settleMs: Int64 = 1000

  func recordActivity(_ kind: String, session: String? = nil, at t: Int64 = nowMs(), _ data: [String: JSON]) {
    guard activity.enabled != false else { return }
    activity.buffer.append(ActivityEvent(t: t, kind: kind, session: session, data: .object(data)))
    if activity.buffer.count > ActivityState.bufferCap { activity.buffer.removeFirst() }
  }

  /// Applies the switch that sbd reported. Turning off drops the events that waited for it. Turning on starts a
  /// visit to the place on screen.
  func activityEnabled(_ enabled: Bool) {
    let wasOff = activity.enabled == false
    activity.enabled = enabled
    if enabled, wasOff { noteNavigation(.replace) }
    guard !enabled else { return }
    activity.settleTimer?.cancel()
    for wait in activity.terminalWaits.values { wait.poll?.cancel() }
    activity = ActivityState(enabled: false, navTokens: activity.navTokens)
  }

  /// Sends the buffer to sbd every `flushEvery` seconds, or now with `force`. A failure, such as an sbd from
  /// before the activity log, keeps the events for the next try and shows nothing.
  func flushActivity(force: Bool = false) {
    guard activity.enabled == true, !activity.flushing, !activity.buffer.isEmpty,
      force || Date().timeIntervalSince(activity.lastFlush) >= ActivityState.flushEvery
    else { return }
    let batch = activity.buffer
    activity.buffer = []
    activity.flushing = true
    activity.lastFlush = Date()
    let send = send
    DispatchQueue.global(qos: .utility).async {
      let ok = Self.post(batch, send)
      Task { @MainActor in
        self.activity.flushing = false
        guard !ok, self.activity.enabled == true else { return }
        self.activity.buffer = Array((batch + self.activity.buffer).suffix(ActivityState.bufferCap))
      }
    }
  }

  /// Sends the buffer before the app quits.
  func flushActivityNow() {
    guard activity.enabled == true, !activity.buffer.isEmpty else { return }
    _ = Self.post(activity.buffer, sendAtQuit)
    activity.buffer = []
  }

  nonisolated static func post(_ batch: [ActivityEvent], _ send: (String, [String: JSON]) throws -> JSON) -> Bool {
    guard let events = try? JSON(encoding: batch) else { return false }
    var args: [String: JSON] = ["events": events]
    if let build = BuildInfo.current { args["build"] = .string(build) }
    return (try? send("activity-record", args)) != nil
  }

  // MARK: Commands

  /// Records the command and the input that ran it, then runs `action`. Without `input`, the input comes from
  /// the event that AppKit is handling. A command that changes the place
  /// marks the navigation with `command`, or with `back` or `forward`.
  func track(_ command: ActivityCommand, input: String? = nil, _ action: () -> Void) {
    let via = input ?? Self.input(NSApp?.currentEvent)
    recordActivity("command", ["name": .string(command.rawValue), "via": .string(via)])
    withNavVia(command.navVia, action)
  }

  /// The input that an event came from. A launch hook runs with no current event.
  static func input(_ event: NSEvent?) -> String {
    guard let event else { return "launch" }
    switch event.type {
    case .keyDown, .keyUp: return "key"
    case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp: return "click"
    case .otherMouseDown, .otherMouseUp: return "mouse-button"
    case .swipe, .scrollWheel, .gesture, .beginGesture, .endGesture: return "swipe"
    default: return "other"
    }
  }

  /// Runs `action` as a navigation that `via` started, unless an outer call already named one.
  func withNavVia(_ via: String?, _ action: () -> Void) {
    let outer = activity.navVia
    if outer == nil { activity.navVia = via }
    action()
    activity.navVia = outer
  }

  // MARK: Navigation

  /// `navigate` calls this each time it records a location. A push is the user's navigation. A replace that no
  /// user entry point named is the app's own, such as a refresh that drops the selected session, and records
  /// `auto`. The place counts once it stays on screen for `settleMs` from the time at which the user entered it.
  /// A click in the place that is settling changes only `via`, and a refresh, which replaces the location every
  /// second, changes nothing.
  func noteNavigation(_ mode: NavRecord, at t: Int64 = nowMs()) {
    guard activity.enabled != false else { return }
    let via = activity.navVia ?? (mode == .push ? "list" : "auto")
    let place = activityPlace(location)
    if let pending = activity.pendingNav {
      if place.isSame(as: pending.place) {
        if mode == .push || activity.navVia != nil { activity.pendingNav?.via = via }
        return
      }
      // The timer can run after the call that leaves the place.
      if t - pending.t >= Self.settleMs { recordNavigation(pending) }
    }
    if let recorded = activity.place, place.isSame(as: recorded) {
      activity.pendingNav = nil
      return
    }
    activity.navTokens += 1
    let token = activity.navTokens
    activity.pendingNav = ActivityState.PendingNav(place: place, via: via, t: t, token: token)
    activity.settleTimer?.cancel()
    activity.settleTimer = Task { @MainActor in
      try? await Task.sleep(nanoseconds: UInt64(Self.settleMs) * 1_000_000)
      if !Task.isCancelled { self.settleNavigation(token) }
    }
  }

  /// `navigate` calls this for every change of the place, the Inbox item, or the Inbox's pane.
  /// Both calls read one time, so the call that records an item's stay has recorded the move into the Inbox.
  func noteLocationChange(_ mode: NavRecord) {
    let t = nowMs()
    noteNavigation(mode, at: t)
    noteInboxShown(at: t)
    noteLook()
  }

  func settleNavigation(_ token: Int) {
    guard let pending = activity.pendingNav, pending.token == token else { return }
    activity.pendingNav = nil
    if activityPlace(location).isSame(as: pending.place) { recordNavigation(pending) }
  }

  /// Reads the kind of the pending session again, because a session that sbd just made has no kind until a refresh
  /// lists it.
  private func recordNavigation(_ pending: ActivityState.PendingNav) {
    let place = pending.place.session.map(activityPlace(session:)) ?? pending.place
    var data: [String: JSON] = ["to": .string(place.kind), "via": .string(pending.via)]
    if let from = activity.place { data["from"] = .string(from.kind) }
    if let state = place.session.flatMap(summary)?.state { data["state"] = .string(state.rawValue) }
    activity.place = place
    recordActivity("nav", session: place.session, at: pending.t, data)
  }

  func activityPlace(_ location: NavLocation) -> ActivityPlace {
    switch location.place {
    case .sessions: return ActivityPlace(kind: "sessions")
    case .board: return ActivityPlace(kind: "board")
    case .chats: return ActivityPlace(kind: "chats")
    case .inbox: return ActivityPlace(kind: "inbox")
    case .issues: return ActivityPlace(kind: "issues")
    case .loops: return ActivityPlace(kind: "loops")
    case .selfDriving: return ActivityPlace(kind: "self-driving")
    case .source: return ActivityPlace(kind: "source")
    case .session(let id): return activityPlace(session: id)
    }
  }

  private func activityPlace(session id: String) -> ActivityPlace {
    switch summary(id)?.kind {
    case .manager: return ActivityPlace(kind: "manager", session: id)
    case .chat: return ActivityPlace(kind: "chat", session: id)
    case .operator: return ActivityPlace(kind: "operator", session: id)
    case .operatorChat: return ActivityPlace(kind: "operator-chat", session: id)
    case .work, nil: return ActivityPlace(kind: "session", session: id)
    }
  }

  // MARK: The Inbox

  /// Records that the Inbox showed an item in one pane, once that stayed on screen for `settleMs` with the app in
  /// front and the main window open. Each refresh calls it, and so does each change of the location and each
  /// `noteFront`, so the time is one unbroken stay. The call that ends a stay records it too. An item or a pane
  /// that comes back on screen records again. sbd reads the first event for when the item was shown, and the last
  /// for its pane.
  func noteInboxShown(at t: Int64 = nowMs()) {
    var current: ActivityState.InboxShown?
    if activity.enabled == true, isAppActive(), showsMainWindow(), visibleView == .inbox, !showsMultiSelectionPane,
      let id = currentInboxItem, let session = sessions.first(where: { $0.id == id }), let ref = session.triage?.ref
    {
      let terminal = TriageDetail.pane(for: session, showingTerminal: showingTerminal) == .terminal
      current = ActivityState.InboxShown(session: id, ref: ref, terminal: terminal, t: t)
    }
    let shown = activity.inboxShown
    if let shown, !shown.recorded, t - shown.t >= Self.settleMs {
      activity.inboxShown?.recorded = true
      recordActivity("inbox.shown", session: shown.session, at: shown.t, ["terminal": .bool(shown.terminal)])
    }
    if let shown, let current, shown.session == current.session, shown.ref == current.ref,
      shown.terminal == current.terminal
    {
      return
    }
    activity.inboxShown = current
  }

  /// Records `activate` when the app's main window comes in front, and `deactivate` when it stops being there: the
  /// app goes to the background, or the window closes while another window keeps the app active. Each refresh calls
  /// it, and so does each notification of `observeActivity`.
  func noteFront() {
    let front = isAppActive() && showsMainWindow()
    if activity.enabled != false, activity.front != front {
      activity.front = front
      recordActivity("app", ["event": front ? "activate" : "deactivate"])
    }
    noteInboxShown()
    noteLook()
  }

  /// Where the user is when they act on the session's item, or with no session, on a project. An act on a session
  /// that the view doesn't show, as from a list's context menu, is `other`.
  func actionPlace(_ id: String?) -> ActionPlace {
    switch visibleView {
    case .inbox where id != nil && currentInboxItem == id && !showsMultiSelectionPane:
      guard let session = sessions.first(where: { $0.id == id }) else { return .inbox }
      return TriageDetail.pane(for: session, showingTerminal: showingTerminal) == .terminal ? .inboxTerminal : .inbox
    case .board: return .board
    case nil where id != nil && selection == id: return .session
    default: return .other
    }
  }

  /// The request's arguments with the user's place, when the request can resolve an Inbox item and the log is on.
  /// `place` is for a caller that acts on another session's item. A request that names no session, such as a
  /// project's pause, takes the place of the view.
  func addingPlace(_ op: String, _ args: [String: JSON], _ place: ActionPlace?) -> [String: JSON] {
    guard activity.enabled == true, InboxOutcome(op: op, args: .object(args)) != nil else { return args }
    let place = place ?? actionPlace(args["session"]?.string)
    return args.merging(["place": .string(place.rawValue)]) { $1 }
  }

  // MARK: Terminal waits

  /// Starts timing how long the session's terminals take to become usable: the terminals have attached and
  /// claude is live. The connection calls it once the selection rests. While claude isn't live, it asks sbd for the
  /// session every 200 ms, for at most `ActivityKinds.terminalWaitLimitMs`.
  func beginTerminalWait(_ id: String) {
    // sbd's open does not start claude in a paused session, so the wait could only time out.
    let session = summary(id)
    guard activity.enabled == true, activity.terminalWaits[id] == nil, session?.pause == nil else { return }
    let live = session?.live ?? false
    let start = nowMs()
    var wait = ActivityState.TerminalWait(start: start, wasLive: live, live: live)
    if !live {
      let send = send
      wait.poll = Task { @MainActor in
        while !Task.isCancelled, nowMs() - start < ActivityKinds.terminalWaitLimitMs {
          try? await Task.sleep(nanoseconds: 200_000_000)
          let live = await Task.detached { (try? send("get", ["session": .string(id)]))?["live"]?.bool ?? false }
            .value
          if live, !Task.isCancelled { return self.terminalWaitProgressed(id) { $0.live = true } }
        }
        if !Task.isCancelled { self.timeOutTerminalWait(id) }
      }
    }
    activity.terminalWaits[id] = wait
  }

  /// Times the session's terminal wait from a `TerminalConnection`'s progress.
  func terminalObserver(_ id: String) -> TerminalConnection.Observer {
    TerminalConnection.Observer(
      opening: { [weak self] in self?.beginTerminalWait(id) },
      opened: { [weak self] in self?.terminalsAttached(id) },
      failed: { [weak self] in self?.recordError("open", $0, session: id) })
  }

  func terminalsAttached(_ id: String) {
    terminalWaitProgressed(id) { $0.attached = true }
  }

  /// Records a wait that the user left before the terminals were usable.
  func endTerminalWait(_ id: String) {
    guard let wait = activity.terminalWaits.removeValue(forKey: id) else { return }
    wait.poll?.cancel()
    recordTerminalReady(id, wait, left: true)
  }

  /// Records a wait whose claude didn't go live within `ActivityKinds.terminalWaitLimitMs`, and stops timing it.
  func timeOutTerminalWait(_ id: String) {
    guard let wait = activity.terminalWaits.removeValue(forKey: id) else { return }
    recordTerminalReady(id, wait, left: false, timedOut: true)
  }

  private func terminalWaitProgressed(_ id: String, _ change: (inout ActivityState.TerminalWait) -> Void) {
    guard var wait = activity.terminalWaits[id] else { return }
    change(&wait)
    guard wait.attached, wait.live else {
      activity.terminalWaits[id] = wait
      return
    }
    activity.terminalWaits[id] = nil
    wait.poll?.cancel()
    recordTerminalReady(id, wait, left: false)
  }

  private func recordTerminalReady(
    _ id: String, _ wait: ActivityState.TerminalWait, left: Bool, timedOut: Bool = false
  ) {
    var data: [String: JSON] = [
      "ms": .number(Double(nowMs() - wait.start)), "wasLive": .bool(wait.wasLive), "left": .bool(left),
    ]
    if timedOut { data["timedOut"] = true }
    recordActivity("terminal.ready", session: id, data)
  }

  // MARK: App and window

  /// Records the app's launch, each time its main window comes in front or stops being there, its quit, and the
  /// main window's size after each resize and full-screen change.
  func observeActivity() {
    recordActivity("app", ["event": "launch"])
    withNavVia("launch") { noteNavigation(.replace) }
    recordWindow(NSApp?.switchboardWindow)
    let center = NotificationCenter.default
    for name in [
      NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
      NSWindow.didBecomeMainNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
    ] {
      center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.noteFront() }
      }
    }
    // The window is still open while AppKit posts this.
    center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] _ in
      DispatchQueue.main.async { self?.noteFront() }
    }
    center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) {
      [weak self] _ in
      MainActor.assumeIsolated {
        self?.noteInboxShown()
        self?.recordActivity("app", ["event": "quit"])
        self?.flushActivityNow()
      }
    }
    for name in [
      NSWindow.didEndLiveResizeNotification, NSWindow.didEnterFullScreenNotification,
      NSWindow.didExitFullScreenNotification,
    ] {
      center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
        let window = note.object as? NSWindow
        MainActor.assumeIsolated { self?.recordWindow(window) }
      }
    }
  }

  func recordWindow(_ window: NSWindow?) {
    guard let window, window === NSApp?.switchboardWindow else { return }
    recordWindowSize(window.contentLayoutRect.size, fullScreen: window.styleMask.contains(.fullScreen))
  }

  func recordWindowSize(_ size: CGSize, fullScreen: Bool) {
    recordActivity(
      "window",
      [
        "width": .number(Double(Int(size.width))), "height": .number(Double(Int(size.height))),
        "fullScreen": .bool(fullScreen),
      ])
  }

  /// Records a failed request by its name and the kind of failure. The error's message stays out of the log.
  func recordError(_ op: String, _ error: Error, session: String? = nil) {
    let place = ActivityKinds.requests.contains(op) ? op : "other"
    recordActivity(
      "error", session: session, ["where": .string(place), "code": .string(ActivityKinds.errorCode(error))])
  }
}

extension MainView {
  /// The View menu command that shows the view.
  var activityCommand: ActivityCommand {
    switch self {
    case .inbox: .showInbox
    case .sessions: .showSessions
    case .board: .showBoard
    case .chats: .showChats
    case .issues: .showIssues
    case .loops: .showLoops
    case .selfDriving: .showSelfDriving
    case .source: .showSource
    }
  }
}
