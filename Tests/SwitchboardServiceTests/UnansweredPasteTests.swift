import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let mini = SiteKey.host("mini")

/// The session s1 on a host whose tmux is a script. The script keeps the text of claude's prompt box, the text that
/// Enter submitted, and the last mark in files, and it logs each paste, each Enter, and each read of the mark that ran.
/// sbd's pastes run through it as they do on a real host.
private final class PasteHost {
  /// The tmux command that a fault applies to.
  enum Step: String { case paste, enter }

  /// What the next run of a command does in place of answering.
  enum Fault: String {
    /// It runs, and then ends with the status that a timeout gives.
    case lost
    /// It ends with that status and doesn't run.
    case cut
    /// It runs, and then waits for the link to drop.
    case blocks
    /// tmux refuses it.
    case fails
  }

  let folder: String
  let service: Service
  private var hooks: UInt64 = 0

  init(folder: String, service: Service) {
    self.folder = folder
    self.service = service
  }

  static let config = offlineConfig.merging(["pasteSettleSeconds": 0, "claudeConfigDirs": []]) { $1 }

  static func install(in folder: String) throws {
    let script = """
      d=\(shellQuote(folder))
      [ "$1" = -S ] && shift 4
      run() {
        if mv "$d/$1-cut" "$d/used" 2>/dev/null; then
          [ "$1" = enter ] && printf %s "$mark" >"$d/late"
          exit 143
        fi
        if mv "$d/$1-fails" "$d/used" 2>/dev/null; then echo "can't find pane" >&2; exit 1; fi
        "do_$1"
        if mv "$d/$1-lost" "$d/used" 2>/dev/null; then exit 143; fi
        if mv "$d/$1-blocks" "$d/blocked" 2>/dev/null; then
          while [ -e "$d/blocked" ]; do /bin/sleep 0.05; done
        fi
        exit 0
      }
      do_paste() { cat "$d/buffer" >>"$d/box"; printf 'paste %s\\n' "$(cat "$d/buffer")" >>"$d/log"; }
      do_enter() { : >"$d/box"; [ -z "$mark" ] || printf %s "$mark" >"$d/mark"; echo enter >>"$d/log"; }
      case $1 in
      load-buffer) cat >"$d/buffer" ;;
      paste-buffer) run paste ;;
      send-keys)
        mark=
        case " $* " in *" @sb-entered "*) for mark; do :; done ;; esac
        run enter
        ;;
      capture-pane) if [ -s "$d/box" ]; then cat "$d/typed"; else cat "$d/empty"; fi ;;
      display-message)
        case "$*" in
        *@sb-entered*)
          echo read >>"$d/log"
          [ -e "$d/silent" ] && exit 143
          if [ -e "$d/no-server" ]; then echo "no server running on /tmp/s" >&2; exit 1; fi
          if [ -e "$d/no-session" ]; then echo 'session entered'; exit 0; fi
          printf 'sessions1-claude entered%s\\n' "$(cat "$d/mark" 2>/dev/null)"
          ;;
        *) echo 0 ;;
        esac
        ;;
      esac
      exit 0

      """
    try writeStub("\(folder)/tmux", script)
    for (name, typed) in [("empty", ""), ("typed", "some text")] {
      try Data(promptBoxScreen(typed).utf8).write(to: URL(fileURLWithPath: "\(folder)/\(name)"))
    }
  }

  // MARK: The host

  func set(_ file: String, _ text: String = "") throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: "\(folder)/\(file)"))
  }

  func clear(_ file: String) { try? FileManager.default.removeItem(atPath: "\(folder)/\(file)") }

  func has(_ file: String) -> Bool { FileManager.default.fileExists(atPath: "\(folder)/\(file)") }

  func fault(_ step: Step, _ fault: Fault) throws { try set("\(step.rawValue)-\(fault.rawValue)") }

  private var log: [String] {
    ((try? String(contentsOfFile: "\(folder)/log", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
  }

  var pastes: [String] { log.filter { $0.hasPrefix("paste ") }.map { String($0.dropFirst("paste ".count)) } }
  var enters: Int { log.count { $0 == "enter" } }
  var reads: Int { log.count { $0 == "read" } }

  /// Waits for `count` more reads of the mark, so sbd has checked again since the call.
  func waitForReads(_ count: Int) throws {
    let before = reads
    try wait("\(count) more reads of the mark") { self.reads >= before + count }
  }

  /// tmux runs an Enter that it cut earlier, after sbd read that it had not run.
  func runLateEnter() throws {
    try set("mark", String(contentsOfFile: "\(folder)/late", encoding: .utf8))
    try set("box")
  }

  // MARK: sbd

  func start() throws {
    var session = Session(id: "s1", name: "s1", cwd: "/tmp", claudeSessionId: "u-s1", created: 5)
    session.host = "mini"
    session.started = true
    try service.queue.sync {
      try service.addEntry(session)
      service.record("s1", "started", ["trigger": "send"])
      service.record("s1", "SessionStart", ["source": "startup"])
    }
    setClaude(pid: 4242)
  }

  /// Installs an answered read of the host. The session's claude has the pid, or its pane is gone with nil.
  func setClaude(pid: Int?) {
    service.queue.sync {
      service.siteStates[mini, default: SiteState()].reconciledOn = service.sites.site(mini)?.facts?.epoch
      var read = Service.Snapshot()
      read.taken = nowMs()
      read.connection = service.sites.site(mini)?.facts?.epoch
      if let pid {
        read.panes = ["s1-claude": PaneRow(pid: pid, dead: false, clients: 0)]
        read.claudePids = ["s1": pid]
      }
      service.install(read, onSite: mini)
    }
  }

  /// The session's claude exits, and the tick records it.
  func endClaude() {
    setClaude(pid: nil)
    _ = service.queue.sync { service.record("s1", "exited", [:]) }
  }

  /// A failed start and then a launch for a waiting message, whose claude reported its SessionStart.
  func startNextClaude() throws {
    try service.queue.sync {
      service.noteFailedRelaunch("s1", APIError("claude exited before it got the message"), now: nowMs())
      var e = try #require(service.entries["s1"])
      e.facts.lastLaunch = nowMs()
      e.facts.lastStart = e.facts.lastLaunch
      e.launchedForMessage = true
      e.pasteBeganSinceLaunch = false
      service.entries["s1"] = e
    }
  }

  func pause() throws {
    try service.queue.sync { try service.update("s1") { $0.pause = Pause(by: .you, since: 1) } }
  }

  func send(_ text: String) throws {
    _ = try service.queue.sync { try service.deliver("s1", text, by: .you, trigger: .send) }
  }

  /// Records a hook of the session's claude the way the host's socket and its spool do. With `ranAt`, claude ran the
  /// hook at that time on sbd's clock.
  func hook(_ kind: String, _ extra: [String: JSON] = [:], ranAt: Int64? = nil) throws {
    hooks += 1
    let clock = (ranAt ?? nowMs()) - (service.sites.site(mini)?.clockOffsetMs ?? 0)
    let digits = String(UInt64(clock) * 1_000_000 + hooks)
    let id = try #require(HostEventID("\(String(repeating: "0", count: 20 - digits.count))\(digits)-77-a1b2"))
    let payload = JSON.object(extra.merging(["hook_event_name": .string(kind), "session_id": "u-s1"]) { $1 })
    try #require(try service.queue.sync { try service.applyHostEvent("s1", id, payload) != nil })
  }

  func prompt(_ text: String) throws { try hook("UserPromptSubmit", ["prompt": .string(text)]) }

  func stop() throws { try hook("Stop", ["last_assistant_message": "Done."]) }

  /// The user presses Enter on the text in the box. The hook reaches sbd before the box shows empty.
  func submitBox(_ text: String) throws {
    try prompt(text)
    try set("box")
    try stop()
  }

  /// The delivery events of the message, oldest first, or of every message with nil.
  func deliveries(_ text: String? = nil) throws -> [String] {
    try events("pasting", "requeued", "delivered", "delivery_unknown")
      .filter { text == nil || $0.data["text"]?.string == text }.map(\.kind)
  }

  func events(_ kinds: String...) throws -> [Event] {
    try service.queue.sync { try service.store.events(session: "s1", kinds: kinds) }
  }

  var entry: Service.Entry? { service.queue.sync { service.entries["s1"] } }

  var pending: [String] { entry?.pending.map(\.text) ?? [] }

  func wait(_ what: String, _ done: () throws -> Bool) throws {
    guard waitUntil(seconds: 20, { (try? done()) == true }) else {
      throw APIError("timed out waiting for \(what). events: \(try deliveries()), log: \(log), pending: \(pending)")
    }
  }

  func waitFor(_ kind: String, _ text: String) throws {
    try wait("\(kind) of \(text)") { try deliveries(text).contains(kind) }
  }

  /// Waits until sbd put the message of a paste that got no answer back in the queue.
  func waitForUnanswered(_ text: String) throws {
    try wait("the paste of \(text) to go back") {
      try deliveries(text).last == "pasting" && self.pending.contains(text) && self.entry?.pastesOpen == 0
    }
  }

  /// Sends the text and loses the host's answer to Enter. The host also stays silent about the mark, so sbd has no
  /// outcome when this returns.
  func sendUnanswered(_ text: String, enter: Fault) throws {
    try set("silent")
    try fault(.enter, enter)
    try send(text)
    try waitForUnanswered(text)
  }

  /// Queues the text ahead of the message `other`, as a resume does. With `held`, it first waits until sbd saw that
  /// the prompt box holds the text of `other`.
  func queue(_ text: String, aheadOf other: String, held: Bool) throws {
    // sbd takes the other message from the queue while it reads the box, and then puts it back in front.
    try wait("\(text) to go in front") {
      try self.service.queue.sync {
        guard let e = self.service.entries["s1"], e.pastesOpen == 0, e.pending.map(\.text) == [other],
          !held || e.heldText == other
        else { return false }
        let sent = try self.service.recordSent("s1", text, .queued, by: .you, from: nil, extra: ["first": true])
        self.service.entries["s1"]?.pending.insert(Service.QueuedMessage(text: text, sent: sent), at: 0)
        return true
      }
    }
  }

  func dropLink() { service.sites.link(mini)?.disconnect() }

  /// Connects the link again and runs the reconcile, which finds no pane on the host.
  func reconnect() throws {
    let link = try #require(service.sites.link(mini))
    link.connect()
    try wait("the link") { link.status.state == .connected }
    try service.reconcile(mini)
  }

  /// Starts a second sbd on the same home. The first one forgets the session, so it records and pastes nothing more.
  func restart() throws -> PasteHost {
    service.queue.sync { service.entries.removeAll() }
    dropLink()
    let next = try Service(home: service.home, sbPath: "/usr/bin/true")
    try onLargeStack { try next.load() }
    next.queue.sync {}
    let host = PasteHost(folder: folder, service: next)
    host.hooks = hooks + 1000
    return host
  }

  func end() {
    service.queue.sync { service.entries.removeAll() }
    dropLink()
  }

  /// A restart of sbd has to build the queue that the running sbd holds.
  func expectReplayHasTheSameQueue(sourceLocation: SourceLocation = #_sourceLocation) throws {
    let (live, log, session) = try service.queue.sync {
      let e = try #require(service.entries["s1"])
      return (e.pending.map { $0.sent?.id }, try service.store.events(session: "s1"), e.session)
    }
    #expect(
      SessionReplay.replaying(log, session: session).pending.map(\.sent) == live, sourceLocation: sourceLocation)
  }
}

private func withPasteHost(runtime: ServiceRuntime = ServiceRuntime(), _ body: (PasteHost) throws -> Void) throws {
  let folder = try makeShortTempFolder()
  // A run that waits in the script ends once the folder is gone.
  defer { try? FileManager.default.removeItem(atPath: folder) }
  try PasteHost.install(in: folder)
  try withReadyService(host: ["tmux": .string("\(folder)/tmux")], config: PasteHost.config, runtime: runtime) {
    _, service, _ in
    let host = PasteHost(folder: folder, service: service)
    defer { host.end() }
    try host.start()
    try body(host)
  }
}

/// sbd pastes a message into a session on a host, and the host's answer is lost. sbd asks the host whether Enter ran
/// before it pastes the message again (#1150).
@Suite(.timeLimit(.minutes(2))) struct UnansweredPasteTests {
  static let text = "Fix the cache"

  // MARK: What ran

  @Test func anEnterThatRanAndLostItsAnswerIsDeliveredOnce() throws {
    try withPasteHost { host in
      try host.fault(.enter, .lost)

      try host.send(Self.text)
      try host.waitFor("delivered", Self.text)

      #expect(try host.deliveries() == ["pasting", "delivered"])
      #expect(host.pastes == [Self.text])
      #expect(host.enters == 1)
      #expect(host.pending.isEmpty)
      try host.expectReplayHasTheSameQueue()
    }
  }

  @Test func anEnterWhoseAnswerADroppedLinkLostIsDeliveredOnceAfterTheReconnect() throws {
    try withPasteHost { host in
      try host.fault(.enter, .blocks)

      try host.send(Self.text)
      try host.wait("Enter to run") { host.has("blocked") }
      host.dropLink()
      try host.waitForUnanswered(Self.text)
      host.clear("blocked")
      // The retry of the lost paste runs while the link is down, so only the reconcile can start the check.
      Thread.sleep(forTimeInterval: 1.5)
      #expect(try host.deliveries() == ["pasting"])
      try host.reconnect()
      try host.waitFor("delivered", Self.text)

      #expect(try host.deliveries() == ["pasting", "delivered"])
      #expect(host.pastes == [Self.text])
      #expect(host.enters == 1)
      try host.expectReplayHasTheSameQueue()
    }
  }

  @Test func aPasteOfWhichNothingRanIsPastedOnceMore() throws {
    try withPasteHost { host in
      try host.fault(.paste, .cut)

      try host.send(Self.text)
      try host.waitFor("delivered", Self.text)

      #expect(try host.deliveries() == ["pasting", "requeued", "pasting", "delivered"])
      #expect(host.pastes == [Self.text])
      #expect(host.enters == 1)
      try host.expectReplayHasTheSameQueue()
    }
  }

  /// The paste reached the prompt box and Enter did not.
  @Test(arguments: [true, false])
  func textThatWaitsInTheBoxIsPastedAgainOnlyWhenTheUserClearsIt(submits: Bool) throws {
    try withPasteHost { host in
      try host.fault(.paste, .lost)
      try host.send(Self.text)
      try host.waitFor("requeued", Self.text)
      try host.wait("sbd to see the text in the box") { host.entry?.heldText == Self.text }
      #expect(host.pastes == [Self.text])
      #expect(host.pending == [Self.text])

      if submits { try host.submitBox(Self.text) } else { try host.set("box") }
      try host.waitFor("delivered", Self.text)

      #expect(
        try host.deliveries() == ["pasting", "requeued"] + (submits ? ["delivered"] : ["pasting", "delivered"]))
      #expect(host.pastes.count == (submits ? 1 : 2))
      #expect(host.pending.isEmpty)
      // A prompt that the log already holds ends the wait for one.
      #expect((host.entry?.inFlight == nil) == submits)
      try host.expectReplayHasTheSameQueue()
    }
  }

  /// A menu hid the prompt box for a minute after the user submitted the text.
  @Test func aMessageThatArrivedEndsTheReportOfAMissingPromptBox() throws {
    try withPasteHost { host in
      try host.fault(.paste, .lost)
      try host.send(Self.text)
      try host.waitFor("requeued", Self.text)
      try host.wait("sbd to see the text in the box") { host.entry?.heldText == Self.text }

      try host.prompt(Self.text)
      _ = host.service.queue.sync {
        host.service.record("s1", SessionFacts.promptBoxEvent, ["shown": false])
      }
      #expect(host.entry?.facts.promptBoxMissing == true)
      try host.set("box")
      try host.stop()
      try host.waitFor("delivered", Self.text)

      #expect(host.entry?.facts.promptBoxMissing == false)
      #expect(host.pastes == [Self.text])
    }
  }

  /// tmux can run the Enter after it answered that Enter had not run.
  @Test func anEnterThatRunsAfterTheFirstCheckIsFoundBeforeTheNextPaste() throws {
    try withPasteHost { host in
      try host.fault(.enter, .cut)
      try host.send(Self.text)
      try host.waitFor("requeued", Self.text)

      try host.runLateEnter()
      try host.waitFor("delivered", Self.text)

      #expect(try host.deliveries() == ["pasting", "requeued", "delivered"])
      #expect(host.pastes == [Self.text])
    }
  }

  @Test func tmuxsOwnFailureRequeuesTheMessageWithoutACheck() throws {
    try withPasteHost { host in
      try host.fault(.enter, .fails)

      try host.send(Self.text)
      try host.waitFor("requeued", Self.text)
      try host.set("box")
      try host.waitFor("delivered", Self.text)

      #expect(try host.deliveries() == ["pasting", "requeued", "pasting", "delivered"])
      #expect(host.reads == 0)
    }
  }

  /// The host got nothing of the paste, so sbd needs no read of the mark before it pastes again.
  @Test(arguments: ["load-buffer", "paste-buffer"])
  func aPasteThatWasNotSentGoesBackWithoutACheck(command: String) throws {
    let ssh = AnswerHookSSH()
    try withPasteHost(runtime: ssh.runtime) { host in
      ssh.beforeSend(where: { $0.contains(command) }) { try Unsent.shellBusy.refuse(on: $0) }

      try host.send(Self.text)
      try host.waitFor("delivered", Self.text)

      try #require(ssh.ran)
      #expect(try host.deliveries() == ["pasting", "requeued", "pasting", "delivered"])
      #expect(host.pastes == [Self.text])
      #expect(host.enters == 1)
      #expect(host.reads == 0)
      try host.expectReplayHasTheSameQueue()
    }
  }

  @Test func aPasteThatADroppedLinkKeptFromTheHostIsPastedOnceAfterTheReconnect() throws {
    let ssh = AnswerHookSSH()
    try withPasteHost(runtime: ssh.runtime) { host in
      ssh.beforeSend(where: { $0.contains("paste-buffer") }) { try Unsent.linkDropped.refuse(on: $0) }

      try host.send(Self.text)
      try host.waitFor("requeued", Self.text)
      #expect(try host.deliveries() == ["pasting", "requeued"])
      #expect(host.pastes.isEmpty)

      try host.reconnect()
      host.setClaude(pid: 4242)
      host.service.queue.sync { host.service.deliverPending("s1", after: 0) }
      try host.waitFor("delivered", Self.text)

      try #require(ssh.ran)
      #expect(try host.deliveries() == ["pasting", "requeued", "pasting", "delivered"])
      #expect(host.pastes == [Self.text])
      #expect(host.reads == 0)
    }
  }

  /// The text is in the box, and the user submits it. A paste without a check would send the message twice.
  @Test func anEnterThatWasNotSentWaitsForACheckAndThePasteIsNotRepeated() throws {
    let ssh = AnswerHookSSH()
    try withPasteHost(runtime: ssh.runtime) { host in
      ssh.beforeSend(where: { $0.contains("Enter") }) { try Unsent.shellBusy.refuse(on: $0) }
      try host.set("silent")

      try host.send(Self.text)
      try host.waitForUnanswered(Self.text)
      try host.waitForReads(1)
      #expect(try host.deliveries() == ["pasting"], "sbd requeued the message before the host answered a check")
      host.clear("silent")
      try host.waitFor("requeued", Self.text)
      try host.wait("sbd to see the text in the box") { host.entry?.heldText == Self.text }
      try host.submitBox(Self.text)
      try host.waitFor("delivered", Self.text)

      try #require(ssh.ran)
      #expect(try host.deliveries() == ["pasting", "requeued", "delivered"])
      #expect(host.pastes == [Self.text])
      #expect(host.enters == 0)
    }
  }

  // MARK: The check

  @Test(arguments: [true, false])
  func aHostThatDoesNotAnswerTheCheckGetsNoPasteAndRecordsNothing(ran: Bool) throws {
    try withPasteHost { host in
      try host.sendUnanswered(Self.text, enter: ran ? .lost : .cut)
      if !ran { try host.set("box") }

      try host.waitForReads(2)
      #expect(try host.deliveries() == ["pasting"])
      #expect(host.pastes == [Self.text])
      #expect(host.pending == [Self.text])

      host.clear("silent")
      try host.waitFor("delivered", Self.text)
      #expect(try host.deliveries() == ["pasting"] + (ran ? ["delivered"] : ["requeued", "pasting", "delivered"]))
      #expect(host.pastes.count == (ran ? 1 : 2))
    }
  }

  /// The host stops answering after it said that Enter had not run.
  @Test func aHostThatDoesNotAnswerTheLastCheckGetsNoPaste() throws {
    try withPasteHost { host in
      try host.fault(.paste, .lost)
      try host.send(Self.text)
      try host.waitFor("requeued", Self.text)

      try host.set("silent")
      try host.set("box")
      try host.waitForReads(2)
      #expect(try host.deliveries() == ["pasting", "requeued"])
      #expect(host.pastes == [Self.text])

      host.clear("silent")
      try host.waitFor("delivered", Self.text)
      #expect(try host.deliveries() == ["pasting", "requeued", "pasting", "delivered"])
      #expect(host.pastes == [Self.text, Self.text])
    }
  }

  /// The read of the host's panes failed too, so the check's retry gave up, and the link stayed up.
  @Test(arguments: [true, false])
  func aHostThatAnswersAgainOnTheSameConnectionGetsTheCheck(tickReads: Bool) throws {
    try withPasteHost { host in
      try host.sendUnanswered(Self.text, enter: .lost)
      host.service.queue.sync { host.service.install(nil, onSite: mini) }
      // The last retry comes at most 2 seconds after a check.
      Thread.sleep(forTimeInterval: 2.5)
      host.clear("silent")
      #expect(try host.deliveries() == ["pasting"])

      host.service.queue.sync {
        #expect(host.service.isReconciled(mini, on: host.service.sites.link(mini)?.status.connection))
        if tickReads { host.service.superviseSites(now: nowMs()) }
      }
      // A request of the app installs its own read of the host.
      if !tickReads { host.setClaude(pid: 4242) }
      try host.waitFor("delivered", Self.text)

      #expect(try host.deliveries() == ["pasting", "delivered"])
      #expect(host.pastes == [Self.text])
    }
  }

  /// What keeps claude from taking a paste. The check types nothing, so it does not wait for the end of any of these.
  enum Busy: String, CaseIterable, CustomTestStringConvertible {
    case turnRuns, paused, stopped
    var testDescription: String { rawValue }
  }

  @Test(arguments: Busy.allCases, [true, false])
  func theCheckRunsWhileClaudeTakesNoPaste(_ busy: Busy, ran: Bool) throws {
    try withPasteHost { host in
      try host.sendUnanswered(Self.text, enter: ran ? .lost : .cut)
      if !ran { try host.set("box") }
      switch busy {
      case .turnRuns: try host.prompt("go on")
      case .paused: try host.pause()
      case .stopped: host.endClaude()
      }

      host.clear("silent")
      try host.waitFor(ran ? "delivered" : "requeued", Self.text)

      #expect(try host.deliveries() == ["pasting", ran ? "delivered" : "requeued"])
      #expect(host.pastes == [Self.text])
      #expect(host.pending == (ran ? [] : [Self.text]))
      try host.expectReplayHasTheSameQueue()
    }
  }

  /// Claude exits after an unanswered paste, and sbd starts the next one before it knows the outcome.
  @Test(arguments: [true, false])
  func theDelayOfTheNextStartEndsOnlyWhenTheMessageArrived(ran: Bool) throws {
    try withPasteHost { host in
      try host.sendUnanswered(Self.text, enter: ran ? .lost : .cut)
      host.service.queue.sync {
        host.service.noteFailedRelaunch("s1", APIError("claude exited before it got the message"), now: nowMs())
        host.service.entries["s1"]?.pasteBeganSinceLaunch = false
      }
      try host.waitForReads(1)
      #expect(host.entry?.relaunchFailure != nil)

      host.clear("silent")
      try host.waitFor(ran ? "delivered" : "requeued", Self.text)

      #expect((host.entry?.relaunchFailure == nil) == ran)
    }
  }

  /// The program of the pane was started again after Enter ran, and the mark is the tmux session's.
  @Test func aClaudeThatStartedAgainAfterEnterRanGetsNoSecondPaste() throws {
    try withPasteHost { host in
      try host.sendUnanswered(Self.text, enter: .lost)
      host.service.queue.sync {
        host.service.record("s1", "exited", [:])
        host.service.record("s1", "resumed", ["trigger": "open"])
        host.service.record("s1", "SessionStart", ["source": "resume"])
      }
      host.setClaude(pid: 4343)

      host.clear("silent")
      try host.waitFor("delivered", Self.text)

      #expect(try host.deliveries() == ["pasting", "delivered"])
      #expect(host.pastes == [Self.text])
    }
  }

  @Test(arguments: ["no-session", "no-server"])
  func aHostWithoutTheTmuxSessionAnswersThatEnterDidNotRun(gone: String) throws {
    try withPasteHost { host in
      try host.sendUnanswered(Self.text, enter: .lost)
      host.endClaude()
      try host.set(gone)

      host.clear("silent")
      try host.waitFor("requeued", Self.text)

      #expect(try host.deliveries() == ["pasting", "requeued"])
      #expect(host.pending == [Self.text])
      try host.expectReplayHasTheSameQueue()
    }
  }

  // MARK: Prompts

  @Test func thePromptOfTheMessageShowsTheDeliveryWhileTheHostIsSilent() throws {
    try withPasteHost { host in
      try host.sendUnanswered(Self.text, enter: .cut)

      try host.prompt(Self.text)
      try host.waitFor("delivered", Self.text)

      #expect(try host.deliveries() == ["pasting", "delivered"])
      #expect(host.pastes == [Self.text])
    }
  }

  /// A prompt that is not the message's.
  enum OtherPrompt: String, CaseIterable, CustomTestStringConvertible {
    /// The user typed a longer prompt that holds the message's text.
    case longer
    case subagents
    var testDescription: String { rawValue }
  }

  @Test(arguments: OtherPrompt.allCases)
  func anotherPromptIsNoSignOfTheMessage(_ other: OtherPrompt) throws {
    try withPasteHost { host in
      try host.sendUnanswered(Self.text, enter: .cut)
      switch other {
      case .longer: try host.prompt("\(Self.text), and then the tests")
      case .subagents: try host.hook("UserPromptSubmit", ["prompt": .string(Self.text), "agent_id": "a1"])
      }

      try host.waitForReads(2)
      #expect(try host.deliveries() == ["pasting"])
      host.clear("silent")
      try host.waitFor("requeued", Self.text)
      try host.set("box")
      try host.stop()
      try host.waitFor("delivered", Self.text)

      #expect(try host.deliveries() == ["pasting", "requeued", "pasting", "delivered"])
      #expect(host.pastes == [Self.text, Self.text])
    }
  }

  /// A hook that the host's spool held until after the paste. sbd raises its time to the session's last event.
  struct SpooledHook: CustomTestStringConvertible {
    var text: String
    var kind: String
    var data: [String: JSON]
    /// When claude ran the hook, in ms after the paste started.
    var ranAfter: Int64
    var isSign: Bool { ranAfter >= 0 }
    var testDescription: String { "\(kind) of \(text) at \(ranAfter)" }

    static let all = [-60_000, -1, 0, 1].flatMap { ranAfter in
      [
        SpooledHook(text: "go on", kind: "UserPromptSubmit", data: ["prompt": "go on"], ranAfter: ranAfter),
        SpooledHook(text: "/clear", kind: "SessionStart", data: ["source": "clear"], ranAfter: ranAfter),
      ]
    }
  }

  @Test(arguments: SpooledHook.all)
  func aSpooledHookIsASignOnlyWhenClaudeRanItAfterThePaste(_ hook: SpooledHook) throws {
    try withPasteHost { host in
      try host.sendUnanswered(hook.text, enter: .cut)
      let pasting = try #require(try host.events("pasting").first)
      Thread.sleep(forTimeInterval: 0.01)
      let last = host.service.queue.sync { host.service.record("s1", "link_down", ["host": "mini"]) }
      try host.hook(hook.kind, hook.data, ranAt: pasting.t + hook.ranAfter)
      let stored = try #require(try host.events(hook.kind).last)
      #expect(stored.t == last.t)

      if hook.isSign {
        try host.waitFor("delivered", hook.text)
        #expect(try host.deliveries() == ["pasting", "delivered"])
      } else {
        try host.waitForReads(2)
        #expect(try host.deliveries() == ["pasting"])
        host.clear("silent")
        try host.waitFor("requeued", hook.text)
      }
    }
  }

  /// The user typed a prompt after the message, and the host delivered that prompt first.
  @Test func aPromptThatTheSpoolHeldBehindANewerOneIsASignOfTheMessage() throws {
    try withPasteHost { host in
      try host.sendUnanswered(Self.text, enter: .cut)
      let pasting = try #require(try host.events("pasting").first)
      try host.hook("UserPromptSubmit", ["prompt": "another", "prompt_id": "p2"], ranAt: pasting.t + 5)
      Thread.sleep(forTimeInterval: 0.01)
      try whileRecordingSpool(host.service) {
        try host.hook("UserPromptSubmit", ["prompt": .string(Self.text), "prompt_id": "p1"], ranAt: pasting.t + 1)
      }
      #expect(try host.events(Event.lateHook).count == 1)

      try host.waitFor("delivered", Self.text)

      #expect(try host.deliveries() == ["pasting", "delivered"])
    }
  }

  @Test func anEqualPromptFromBeforeThePasteIsNoSignOfTheMessage() throws {
    try withPasteHost { host in
      try host.prompt(Self.text)
      try host.stop()

      try host.fault(.paste, .cut)
      try host.send(Self.text)
      try host.waitFor("delivered", Self.text)

      #expect(try host.deliveries() == ["pasting", "requeued", "pasting", "delivered"])
      #expect(host.pastes == [Self.text])
    }
  }

  // MARK: Other messages

  @Test(arguments: [true, false])
  func aSecondMessageGoesOutAfterTheUnansweredOne(ran: Bool) throws {
    try withPasteHost { host in
      try host.sendUnanswered("first", enter: ran ? .lost : .cut)
      if !ran { try host.set("box") }
      try host.send("second")
      try host.waitForReads(1)
      #expect(host.pending == ["first", "second"])

      host.clear("silent")
      try host.waitFor("delivered", "first")
      #expect(host.pending == ["second"])
      try host.prompt("first")
      try host.stop()
      try host.waitFor("delivered", "second")

      #expect(host.pastes == ["first"] + (ran ? [] : ["first"]) + ["second"])
      try host.expectReplayHasTheSameQueue()
    }
  }

  /// A paste can outlast the wait for its prompt, and the next message's paste is then already on the paste queue.
  @Test func aPasteAlreadyOnThePasteQueueWaitsForTheCheckOfTheOneBefore() throws {
    try withPasteHost { host in
      try host.sendUnanswered("first", enter: .cut)
      try host.set("box")
      // A silent check ends here, and the next one is 2 seconds away.
      try host.waitForReads(1)
      try host.service.pasteQueue.sync {
        try host.service.queue.sync {
          host.clear("silent")
          let sent = try host.service.recordSent("s1", "second", .queued, by: .you, from: nil)
          host.service.paste("s1", Service.QueuedMessage(text: "second", sent: sent))
        }
      }
      try host.waitFor("delivered", "first")
      try host.prompt("first")
      try host.stop()
      try host.waitFor("delivered", "second")

      #expect(try host.deliveries("first") == ["pasting", "requeued", "pasting", "delivered"])
      #expect(host.pastes == ["first", "first", "second"])
    }
  }

  /// The mark of the message ahead would replace the one that the host did not tell.
  @Test func aHostThatDoesNotAnswerForAWaitingMessageGetsNoPasteOfTheOneAhead() throws {
    try withPasteHost { host in
      try host.fault(.paste, .lost)
      try host.send("old")
      try host.waitFor("requeued", "old")
      try host.queue("resume", aheadOf: "old", held: true)

      try host.set("silent")
      try host.set("box")
      try host.waitForReads(2)
      #expect(try host.deliveries("resume") == [])
      #expect(host.pastes == ["old"])

      host.clear("silent")
      try host.waitFor("delivered", "resume")
      #expect(host.pastes == ["old", "resume"])
    }
  }

  /// How the unanswered message arrives while a resume message waits ahead of it.
  enum Arrival: String, CaseIterable, CustomTestStringConvertible {
    /// Enter ran before the first check.
    case enterRan
    /// The user pressed Enter on the text after sbd recorded `requeued`.
    case userSubmits
    /// tmux ran the Enter after sbd recorded `requeued`. Only the mark shows it, and the resume message's own paste
    /// replaces the mark.
    case enterRunsLate
    var testDescription: String { rawValue }
  }

  @Test(arguments: Arrival.allCases)
  func aResumeMessageAheadLeavesTheUnansweredOnesEvidence(_ arrival: Arrival) throws {
    try withPasteHost { host in
      try host.sendUnanswered("old", enter: arrival == .enterRan ? .lost : .cut)
      if arrival != .enterRan {
        host.clear("silent")
        try host.waitFor("requeued", "old")
      }
      try host.queue("resume", aheadOf: "old", held: arrival != .enterRan)

      switch arrival {
      case .enterRan: host.clear("silent")
      case .userSubmits: try host.submitBox("old")
      case .enterRunsLate: try host.runLateEnter()
      }
      let lands = arrival == .enterRan ? "old" : "resume"
      try host.waitFor("delivered", lands)
      // The next message waits for the end of this one's turn.
      try host.prompt(lands)
      try host.stop()
      try host.waitFor("delivered", "resume")
      try host.waitFor("delivered", "old")

      #expect(host.pastes.filter { $0 == "old" }.count == 1, "\(host.pastes)")
      #expect(host.pastes.filter { $0 == "resume" }.count == 1, "\(host.pastes)")
      #expect(host.pending.isEmpty)
      try host.expectReplayHasTheSameQueue()
    }
  }

  /// The next claude starts for the resume message and gets nothing while sbd learns that the old message arrived. The
  /// paste of the resume message then waits on Enter, so the delay shows what the old message's arrival changed.
  @Test func anOldMessageThatArrivedKeepsTheDelayOfAResumeMessageInItsPaste() throws {
    try withPasteHost { host in
      try host.sendUnanswered("old", enter: .cut)
      host.clear("silent")
      try host.waitFor("requeued", "old")
      try host.queue("resume", aheadOf: "old", held: true)
      try host.startNextClaude()

      try host.fault(.enter, .blocks)
      try host.runLateEnter()
      try host.wait("Enter of the resume message") { host.has("blocked") }

      #expect(try host.deliveries("old").last == "delivered")
      #expect(host.entry?.relaunchFailure != nil)
      #expect(host.entry?.launchedForMessage == true)
      host.clear("blocked")
      try host.waitFor("delivered", "resume")
      #expect(host.entry?.relaunchFailure == nil)
    }
  }

  /// A prompt that reaches sbd after a launch for a waiting message.
  enum LaunchPrompt: String, CaseIterable, CustomTestStringConvertible {
    case ofThisClaude = "a prompt of this claude"
    case ofEarlierClaude = "a prompt that an earlier claude ran, from the spool"
    case beforeStart = "a prompt before this claude's SessionStart"
    case ofSubagent = "a subagent's prompt"
    var testDescription: String { rawValue }
  }

  @Test(arguments: LaunchPrompt.allCases)
  func onlyAPromptOfTheLaunchedClaudeEndsTheDelay(_ prompt: LaunchPrompt) throws {
    try withPasteHost { host in
      try host.startNextClaude()
      let launch = try #require(host.entry?.facts.lastLaunch)
      if prompt == .beforeStart {
        host.service.queue.sync { host.service.entries["s1"]?.facts.lastStart = launch - 1 }
      }

      try host.hook(
        "UserPromptSubmit",
        ["prompt": "Fix the cache"].merging(prompt == .ofSubagent ? ["agent_id": "a1"] : [:]) { $1 },
        ranAt: prompt == .ofEarlierClaude ? launch - 1_000 : launch + 1_000)

      let ends = prompt == .ofThisClaude
      #expect((host.entry?.relaunchFailure == nil) == ends)
      #expect(host.entry?.launchedForMessage == !ends)
    }
  }

  // MARK: Kinds of messages

  /// Claude Code runs a built-in command without a UserPromptSubmit.
  @Test func aBuiltInCommandIsDeliveredFromTheMark() throws {
    try withPasteHost { host in
      try host.fault(.enter, .lost)

      try host.send("/compact")
      try host.waitFor("delivered", "/compact")

      #expect(try host.deliveries() == ["pasting", "delivered"])
      #expect(host.pastes == ["/compact"])
      #expect(host.entry?.inFlight == nil)
    }
  }

  /// The user presses Enter on a `/clear` in the box. Only the SessionStart of the clear shows it.
  @Test func aClearThatTheUserSubmitsIsNotPastedAgain() throws {
    try withPasteHost { host in
      try host.fault(.paste, .lost)
      try host.send("/clear")
      try host.waitFor("requeued", "/clear")

      try host.hook("SessionStart", ["source": "clear"])
      try host.set("box")
      try host.waitFor("delivered", "/clear")

      #expect(try host.deliveries() == ["pasting", "requeued", "delivered"])
      #expect(host.pastes == ["/clear"])
      #expect(host.entry?.inFlight == nil)
    }
  }

  /// Claude Code also compacts on its own, so its SessionStart doesn't show that the message ran.
  @Test func aCompactionIsNoSignOfAQueuedCompact() throws {
    try withPasteHost { host in
      try host.fault(.paste, .lost)
      try host.send("/compact keep the plan")
      try host.waitFor("requeued", "/compact keep the plan")

      try host.hook("SessionStart", ["source": "compact"])
      try host.set("box")
      try host.waitFor("delivered", "/compact keep the plan")

      #expect(try host.deliveries() == ["pasting", "requeued", "pasting", "delivered"])
      #expect(host.pastes.count == 2)
    }
  }

  @Test func aMessageWithoutASentEventIsDeliveredFromTheMark() throws {
    try withPasteHost { host in
      try host.fault(.enter, .lost)

      host.service.queue.sync {
        host.service.entries["s1"]?.pending.append(Service.QueuedMessage(text: Self.text))
        host.service.deliverPending("s1", after: 0)
      }
      try host.waitFor("delivered", Self.text)

      #expect(try host.deliveries() == ["pasting", "delivered"])
      #expect(host.pastes == [Self.text])
    }
  }

  // MARK: Counts

  @Test(arguments: ["unanswered", "requeued"])
  func theMessageCountsOnce(state: String) throws {
    try withPasteHost { host in
      try host.sendUnanswered(Self.text, enter: .cut)
      if state == "requeued" {
        // sbd would otherwise take the message from the queue to read the prompt box.
        try host.pause()
        host.clear("silent")
        try host.waitFor("requeued", Self.text)
      }

      let refusal = host.service.queue.sync { () -> String in
        host.service.entries["s1"]?.session.manager = true
        do {
          try host.service.refuseConversationRemoval("s1")
          return "no refusal"
        } catch { return "\(error)" }
      }

      let entry = try #require(host.entry)
      #expect(entry.pending.count == 1)
      #expect(entry.unconfirmedMessages == 0)
      #expect(entry.hasMessageOnItsWay)
      #expect(refusal.contains("1 message on its way"), "\(refusal)")
      #expect(!refusal.contains("has not confirmed"), "\(refusal)")
    }
  }

  // MARK: Restarts

  /// The log holds `pasting` with no outcome, so sbd never pastes the message again.
  @Test(arguments: [("Fix the cache", true), ("Fix the cache", false), ("/compact", true)])
  func aRestartBeforeTheCheckReadsTheMarkAndPastesNothing(text: String, ran: Bool) throws {
    try withPasteHost { first in
      try first.sendUnanswered(text, enter: ran ? .lost : .cut)
      let host = try first.restart()
      defer { host.end() }
      host.clear("silent")

      try host.reconnect()
      try host.wait("the outcome") { try host.deliveries().count == 2 }
      host.setClaude(pid: 4242)
      host.service.queue.sync { host.service.deliverPending("s1", after: 0) }

      #expect(try host.deliveries() == ["pasting", ran ? "delivered" : "delivery_unknown"])
      #expect(host.pastes == [text])
      #expect(host.pending.isEmpty)
    }
  }

  @Test(arguments: [true, false])
  func aRestartAfterRequeuedChecksAgainBeforeThePaste(submits: Bool) throws {
    try withPasteHost { first in
      try first.fault(.paste, .lost)
      try first.send(Self.text)
      try first.waitFor("requeued", Self.text)
      let host = try first.restart()
      defer { host.end() }
      try host.reconnect()
      #expect(host.pending == [Self.text])
      host.setClaude(pid: 4242)

      if submits { try host.submitBox(Self.text) } else { try host.set("box") }
      host.service.queue.sync { host.service.deliverPending("s1", after: 0) }
      try host.waitFor("delivered", Self.text)

      #expect(
        try host.deliveries() == ["pasting", "requeued"] + (submits ? ["delivered"] : ["pasting", "delivered"]))
      #expect(host.pastes.count == (submits ? 1 : 2))
      try host.expectReplayHasTheSameQueue()
    }
  }
}
