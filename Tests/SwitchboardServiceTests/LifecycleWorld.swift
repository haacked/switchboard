import Foundation

@testable import SwitchboardCore
@testable import SwitchboardService

/// The text that marks one message. Every token has the same width, so none is part of another.
enum MessageToken {
  static func text(_ number: Int) -> String { String(format: "tok%05d", number) }

  static func all(in text: String) -> [String] {
    text.matches(of: #/tok[0-9]{5}/#).map { String($0.output) }
  }
}

/// What a startup claude shows before its first hook.
enum SimScreen: String, CaseIterable, Sendable {
  case box, blank, unknown, trust
}

/// A prompt that an Enter sent to claude.
struct SimPrompt: Equatable {
  var text: String
  /// Whether the user pressed that Enter on text that held a draft of their own.
  var changed = false
  /// The places in the launch's `pastes` of the pastes that the Enter took out of the box.
  var pastes: [Int] = []
}

/// One claude process and what it holds.
final class SimClaude {
  let pid: Int
  let session: String
  let conversation: String
  let launch: Int
  var screen: SimScreen
  /// The prompt from its arguments, until it submits it.
  var launchPrompt: String?
  /// The text in its prompt box.
  var box = ""
  /// The prompts that Enter sent and that it has not submitted.
  var entered: [SimPrompt] = []
  var reported = false
  var inTurn = false
  var ending = false
  /// How many steps it took, by itself or not.
  var steps = 0
  /// What it does next by itself, and the number of the timer that does it.
  var next: (step: OwnStep, timer: Int)?
  /// The tokens that the user cleared from the box since the last paste.
  var cleared: [String] = []
  /// The numbers of the jobs whose last answer from sbd's read of its screen showed the prompt box empty.
  var emptyBoxReaders: Set<Int> = []

  enum OwnStep { case draw, start, submit, endTurn }

  /// What it can do next, or nil when it waits for the user or for a prompt.
  var ownStep: OwnStep? {
    if ending { return nil }
    // A blank screen is one that claude has not drawn yet.
    if !reported { return screen == .box ? .start : screen == .blank ? .draw : nil }
    if inTurn { return .endTurn }
    return launchPrompt != nil || !entered.isEmpty ? .submit : nil
  }

  init(pid: Int, session: String, conversation: String, launch: Int, screen: SimScreen, launchPrompt: String?) {
    self.pid = pid
    self.session = session
    self.conversation = conversation
    self.launch = launch
    self.screen = screen
    self.launchPrompt = launchPrompt
  }

  /// The tokens that it has and has not submitted.
  var unsubmitted: [String] {
    ([launchPrompt, box].compactMap { $0 } + entered.map(\.text)).flatMap(MessageToken.all)
  }

  /// The tokens that it took and submits once the user clears its screen. Text in the box still needs an Enter.
  var awaitsTheUser: [String] {
    screen == .box ? [] : ([launchPrompt].compactMap { $0 } + entered.map(\.text)).flatMap(MessageToken.all)
  }

  /// The shortest line that sbd takes for a rule. sbd's search for the prompt box takes much longer on a wide one.
  private static let ruleWidth = 10

  var text: String {
    switch screen {
    case .box: return promptBoxScreen(box, ruleWidth: Self.ruleWidth)
    case .blank: return ""
    case .unknown: return "Try the new renderer?\n\n  y/n"
    case .trust:
      return [
        String(repeating: "─", count: Self.ruleWidth), " Trust this folder?", "", " /tmp/work", "",
        " Files here can run code without asking. Learn more", "", " ❯ No, exit", "   Yes, I trust this folder", "",
        " enter to confirm · esc to cancel",
      ].joined(separator: "\n")
    }
  }
}

/// A tmux session with its one pane.
final class SimPane {
  let id: Int
  var pid: Int
  var env: [String: String] = [:]
  /// The words of the command that tmux last started in it, or none for the login shell.
  var command: [String] = []
  var claude: SimClaude?
  /// When its program ended or ends by itself, or nil when it runs on.
  var ends: Int64?
  var exitStatus = 0
  var lastText = ""
  /// The options that sbd set on the pane or on its session. A restart of the pane keeps them.
  var options: [String: String] = [:]
  private let sim: Simulation

  init(id: Int, pid: Int, _ sim: Simulation) {
    self.id = id
    self.pid = pid
    self.sim = sim
  }

  var dead: Bool { ends.map { $0 <= sim.now } ?? false }
}

/// A computer with a tmux server, its claudes, and their files: this Mac or the host.
final class SimComputer {
  let isHost: Bool
  /// The folder that the sessions run in, and the account of their claudes.
  let folder: String
  let account: String
  let tmuxPath: String
  let claudePath: String
  /// The folder of `tmux.sock`, `tmux.conf`, and `sessions`.
  let sbFolder: String
  /// The simulation's clock minus the computer's.
  let clockOffsetMs: Int64
  var panes: [String: SimPane] = [:]
  var buffers: [String: String] = [:]

  init(isHost: Bool, home: String, sbFolder: String, account: String, clockOffsetMs: Int64) {
    self.isHost = isHost
    self.sbFolder = sbFolder
    self.account = account
    self.clockOffsetMs = clockOffsetMs
    folder = "\(home)/work"
    tmuxPath = "\(home)/sim-tmux"
    claudePath = "\(home)/sim-claude"
  }

  var claudes: [SimClaude] { panes.keys.sorted().compactMap { panes[$0]!.dead ? nil : panes[$0]!.claude } }

  func transcript(_ conversation: String) -> String {
    "\(account)/projects/\(ClaudeFolder.name(folder))/\(conversation).jsonl"
  }

  func processTable() -> ProcessTable { .parse(processRows) }

  /// What `ps -o pid=,ppid=,pgid=,args=` prints.
  var processRows: String {
    var rows: [String] = []
    for name in panes.keys.sorted() {
      let pane = panes[name]!
      guard !pane.dead else { continue }
      rows.append("\(pane.pid) 999999 \(pane.pid) /bin/sh -l -i")
      if let claude = pane.claude { rows.append("\(claude.pid) \(pane.pid) \(pane.pid) \(claudePath) --settings x") }
    }
    return rows.joined(separator: "\n")
  }
}

/// What happened to one session in the world. The properties read it and not sbd's own facts.
struct SimHistory {
  struct Launch {
    /// The tokens in its arguments.
    var prompt: [String] = []
    /// `--session-id` or `--resume`.
    var flag = ""
    /// Whether the sbd that started it held the session as started at that moment, or nil when no sbd started it.
    var startKnown: Bool?
    /// Whether that sbd had a paste of the session open at that moment. sbd takes a message out of its queue for a
    /// paste before its log says so.
    var pasteOpen: Bool?
    var pid = 0
    /// The tokens that sbd pasted into it.
    var pasted: [String] = []
    /// Whether sbd sent the first command of a paste to its pane that puts text there. The command can have failed.
    var pasteBegan = false
    var reported = false
    /// Whether claude refused its flag and exited. It then read nothing of its prompt.
    var refused = false
    /// When claude ended, or nil while it runs.
    var ended: Int64?
    /// What it showed when it ended.
    var endScreen: SimScreen?
    /// The tokens that it held and never submitted.
    var unsubmitted: [String] = []
    /// Whether sbd read its trust dialog while it ran.
    var trustRead = false
    /// When sbd stopped it, or else first read a snapshot that shows its pane dead after a list of the panes showed
    /// its end, and so could record the end. Only a session's last claude gets it from a snapshot. A list of the
    /// processes alone doesn't show an end, because sbd then takes claude for one that starts.
    var endSeen: Int64?
    var began: Int64 = 0
    /// When sbd sent its SIGTERM or closed its pane.
    var stoppedAt: Int64?
    var stopped: Bool { stoppedAt != nil }
    /// Each time that sbd sent it a SIGTERM or closed its pane.
    var stops: [Int64] = []
    /// When sbd first read the prompt box after the trust dialog, or after the start.
    var boxRead: Int64?
    var pastes: [Paste] = []
    var submits: [(t: Int64, text: String)] = []
  }
  /// A text that sbd put into a prompt box.
  struct Paste {
    var t: Int64
    var text: String
    /// When sbd took the message from its queue. The paste can wait behind those of other sessions.
    var decided: Int64
    /// Whether sbd had just read the box and found it empty.
    var readEmpty: Bool
    /// Whether its text is in the prompt box. An Enter takes it out, and so does the user who clears the box.
    var inBox = true
    /// When an Enter took it out of the box, and whether the user pressed it.
    var entered: (t: Int64, byUser: Bool)?
    /// Whether the user pressed that Enter on text that they had changed.
    var changed = false
    /// Whether claude submitted the prompt that the Enter made of it.
    var submitted = false
    /// Whether sbd pressed Enter only after claude had ended with the text in its box. tmux takes keys for a dead pane.
    var enteredTooLate = false
  }
  /// One run of a claude's hook command.
  struct Hook {
    var t: Int64
    var name: String
    var launch: Int
    /// Whether sbd was down or could not store it, and nothing sends it again.
    var isLost = false
  }
  var launches: [Launch] = []
  /// The tokens that a claude submitted, in order.
  var received: [String] = []
  /// The places in `received` of the tokens that arrived in a prompt whose text the user had changed.
  var changed: Set<Int> = []
  /// The tokens whose text the user cleared from the box while sbd was about to press Enter on it.
  var cleared: Set<String> = []
  var trace: [(t: Int64, line: String)] = []
  var hooks: [Hook] = []
}

/// The computers that the sessions run on: tmux, the claude processes, git, and the time. It fails the run on a command
/// that it doesn't model.
final class LifecycleWorld: @unchecked Sendable {
  let sim: Simulation
  let home: Home
  let mac: SimComputer
  let host: SimComputer
  /// The connection to the host.
  let link: SimLink
  /// The ids of the sessions on the host.
  let hosted: Set<String>
  let faults: SimFaults
  private var nextNumber = 1
  /// Each format that sbd used, by its text.
  private var formats: [String: SimFormat] = [:]
  private var written: [String: Int64] = [:]
  private(set) var history: [String: SimHistory] = [:]
  /// What the next claude of the session shows.
  var nextScreen: [String: SimScreen] = [:]
  /// How each claude goes on by itself: it starts, submits what it has, and ends its turns. When it is nil, only the
  /// run's steps move the claudes.
  var pace: ClaudePace? {
    didSet {
      for claude in claudes {
        claude.next = nil
        workSoon(claude)
      }
    }
  }
  /// Takes each hook that a claude runs.
  var hook: (SimHook) -> Void = { _ in }
  /// What sbd learns once it gets the answer of the command that runs.
  private var sightings: [(session: String, show: () -> Void)] = []
  /// The launch whose end a list of the panes showed sbd and that no snapshot of sbd shows yet, by session.
  private var endsRead: [String: Int] = [:]
  /// The sbd whose command runs and whether it sent the command on its state queue, or nil when a test runs the
  /// command.
  private var sender: (sbd: SimSbd, onStateQueue: Bool)?

  init(_ sim: Simulation, liveCap: Int?, hosted: Set<String>) throws {
    self.sim = sim
    self.hosted = hosted
    home = Home(path: try makeShortTempFolder())
    faults = SimFaults(sim)
    link = SimLink(sim)
    mac = SimComputer(
      isHost: false, home: home.path, sbFolder: home.path, account: "\(home.path)/account", clockOffsetMs: 0)
    let hostHome = "\(home.path)/host"
    host = SimComputer(
      isHost: true, home: hostHome, sbFolder: "\(hostHome)/.sb", account: "\(hostHome)/.claude",
      clockOffsetMs: 90_000)
    for path in [mac.account, mac.folder] + (hosted.isEmpty ? [] : [host.account, host.folder]) {
      try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }
    try "{}".write(toFile: "\(mac.account)/.claude.json", atomically: true, encoding: .utf8)
    // sbd checks that these files exist and can run. Nothing runs them, and they fail if something does.
    for path in [mac.tmuxPath, mac.claudePath, sshPath] {
      try writeStub(path, "exit 97")
    }
    let ownConfig: [String: JSON] = [
      "claude": .string(mac.claudePath), "tmux": .string(mac.tmuxPath), "shell": "/bin/sh",
      "claudeConfigDirs": [.string(mac.account)],
      "env": ["CLAUDE_CONFIG_DIR": .string(mac.account), "SHELL": "/bin/sh"],
      "triage": ["enabled": false], "sessionNames": ["enabled": false],
      "usage": ["pollSeconds": 0, "keychain": false], "docket": ["pollSeconds": 0], "slack": ["pollSeconds": 0],
      "snapshotEvery": 0, "hostWaitSeconds": 0, "stopWaitSeconds": 0,
    ]
    var config = offlineConfig.merging(ownConfig) { $1 }
    if let liveCap { config["liveCap"] = .number(Double(liveCap)) }
    if !hosted.isEmpty {
      config["ssh"] = .string(sshPath)
      config["hosts"] = [
        Self.hostName: [
          "kind": "ssh", "destination": "sim", "tmux": .string(host.tmuxPath), "claude": .string(host.claudePath),
          "shell": "/bin/sh",
        ]
      ]
    }
    try JSON.object(config).text.write(toFile: home.config, atomically: true, encoding: .utf8)
  }

  func delete() { try? FileManager.default.removeItem(atPath: home.path) }

  func session(_ id: String) -> Session {
    let computer = computer(of: id)
    var s = Session(
      id: id, name: "work-\(id)", cwd: computer.folder, claudeSessionId: "c-\(id)", created: Simulation.start)
    if computer.isHost { s.host = Self.hostName } else { s.claudeConfigDir = computer.account }
    return s
  }

  func computer(of session: String) -> SimComputer { hosted.contains(session) ? host : mac }

  func number() -> Int {
    defer { nextNumber += 1 }
    return nextNumber
  }

  func note(_ session: String, _ line: String) {
    sim.noteActivity()
    history[session, default: SimHistory()].trace.append((sim.now, line))
  }

  /// Changes the record of the claude's launch. It is no activity, so sbd's ticks come as before.
  private func note(_ claude: SimClaude, _ change: (inout SimHistory.Launch) -> Void) {
    change(&history[claude.session]!.launches[claude.launch - 1])
  }

  // MARK: Processes

  /// Above every pid that macOS gives, so a call that escapes the simulation finds no process.
  private func pid() -> Int { 1_000_000 + number() }

  private var claudes: [SimClaude] { mac.claudes + host.claudes }

  func claude(_ session: String) -> SimClaude? {
    guard let pane = computer(of: session).panes["\(session)-claude"], !pane.dead else { return nil }
    return pane.claude
  }

  /// Whether a process of this Mac runs.
  func runs(pid: Int) -> Bool { mac.panes.values.contains { !$0.dead && ($0.pid == pid || $0.claude?.pid == pid) } }

  func signal(_ pid: Int, _ signal: Int32, on computer: SimComputer) {
    guard signal == SIGTERM else { return sim.fail("signal \(signal) to \(pid)") }
    guard let claude = computer.claudes.first(where: { $0.pid == pid }) else { return }
    // sbd goes by its snapshot. It can signal a claude again that it stopped and that has not ended yet.
    guard !claude.ending else { return note(claude) { if $0.stopped { $0.stops.append(sim.now) } } }
    claude.ending = true
    noteStop(claude)
    note(claude.session, "SIGTERM")
    sim.send(on: .global(), after: 0.02, owner: nil) { [self] in end(claude, reports: true) }
  }

  // MARK: Claude

  private func startClaude(_ session: String, in pane: SimPane, on computer: SimComputer) {
    let path = "\(computer.sbFolder)/sessions/\(session)/claude.sh"
    let launcher = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    // On a host, lines for the shell come before the comment that says who wrote the file.
    let lines = launcher.split(separator: "\n").drop { !$0.hasPrefix("# Written by sbd") }
    let words = Self.words(lines.dropFirst().joined(separator: "\n"))
    guard words.first == computer.claudePath,
      let flag = words.firstIndex(where: { ["--resume", "--session-id"].contains($0) })
    else { return sim.fail("can't read the launcher of \(session): \(launcher)") }
    let prompt = words.firstIndex(of: "--").map { words[($0 + 1)...].joined(separator: " ") }
    let pid = pid()
    let held = sender.flatMap { $0.sbd.holds(session, onStateQueue: $0.onStateQueue) }
    history[session, default: SimHistory()].launches.append(
      SimHistory.Launch(
        prompt: MessageToken.all(in: prompt ?? ""), flag: words[flag], startKnown: held?.session.started,
        pasteOpen: held.map { $0.pastesOpen > 0 }, pid: pid, began: sim.now))
    let launch = history[session]!.launches.count
    // claude refuses `--resume` without a transcript and `--session-id` with one, as
    // `IntegrationTests/Fixtures/claude-stub` does. It prints one line and exits before it draws a screen or runs a hook.
    let hasTranscript = FileManager.default.fileExists(atPath: computer.transcript(words[flag + 1]))
    let starts = (words[flag] == "--resume") == hasTranscript
    pane.claude = SimClaude(
      pid: pid, session: session, conversation: words[flag + 1], launch: launch,
      screen: starts ? nextScreen.removeValue(forKey: session) ?? .box : .blank, launchPrompt: prompt)
    note(session, "launch \(launch) \(words[flag]) \(MessageToken.all(in: prompt ?? "").joined(separator: ","))")
    guard starts else {
      note(pane.claude!) { $0.refused = true }
      end(pane.claude!, reports: false)
      pane.lastText =
        hasTranscript
        ? "Error: Session ID \(words[flag + 1]) is already in use."
        : "No conversation found with session ID: \(words[flag + 1])"
      return
    }
    workSoon(pane.claude!)
  }

  /// The words of a line that `shellQuote` wrote.
  private static func words(_ line: String) -> [String] {
    var words: [String] = []
    var word = ""
    var quoted = false
    var open = false
    var escaped = false
    for c in line.trimmingCharacters(in: .newlines) {
      if escaped {
        word.append(c)
        escaped = false
      } else if c == "'" {
        quoted.toggle()
        open = true
      } else if quoted {
        word.append(c)
      } else if c == "\\" {
        escaped = true
      } else if c == " " {
        if open { words.append(word) }
        word = ""
        open = false
      } else {
        word.append(c)
        open = true
      }
    }
    return open ? words + [word] : words
  }

  func payload(_ claude: SimClaude, _ event: String, _ more: [String: JSON] = [:]) -> JSON {
    var payload: [String: JSON] = [
      "hook_event_name": .string(event), "session_id": .string(claude.conversation),
      "cwd": .string(computer(of: claude.session).folder), "transcript_path": .string(transcript(claude)),
    ]
    payload.merge(more) { $1 }
    return .object(payload)
  }

  private func transcript(_ claude: SimClaude) -> String {
    computer(of: claude.session).transcript(claude.conversation)
  }

  /// Runs the claude's hook. The shim on the host first writes the hook to the spool.
  private func run(_ payload: JSON, of claude: SimClaude) {
    let number = history[claude.session]!.hooks.count
    history[claude.session]!.hooks.append(
      SimHistory.Hook(t: sim.now, name: payload["hook_event_name"]?.string ?? "", launch: claude.launch))
    guard computer(of: claude.session).isHost else {
      return hook(SimHook(session: claude.session, payload: payload, number: number))
    }
    let spooled = spool(payload, of: claude, number: number)
    let delay = pace?.hookDelay(claude) ?? 0
    if delay == 0 { return hook(spooled) }
    sim.send(on: .global(), after: delay, owner: nil) { [self] in hook(spooled) }
  }

  func modified(_ path: String) -> Date {
    Date(timeIntervalSince1970: Double(written[path] ?? Simulation.start) / 1000)
  }

  func reportStart(_ claude: SimClaude) {
    guard !claude.reported, !claude.ending, claude.screen == .box else { return }
    claude.reported = true
    claude.steps += 1
    note(claude) { $0.reported = true }
    note(claude.session, "SessionStart")
    let resumed = FileManager.default.fileExists(atPath: transcript(claude))
    run(payload(claude, "SessionStart", ["source": resumed ? "resume" : "startup"]), of: claude)
    workSoon(claude)
  }

  /// Submits the launch's prompt, or else the oldest text that Enter sent.
  func submit(_ claude: SimClaude) {
    guard claude.reported, !claude.ending, !claude.inTurn else { return }
    let prompt: SimPrompt
    if let launch = claude.launchPrompt {
      prompt = SimPrompt(text: launch)
      claude.launchPrompt = nil
    } else if !claude.entered.isEmpty {
      prompt = claude.entered.removeFirst()
    } else {
      return
    }
    claude.inTurn = true
    claude.steps += 1
    let tokens = MessageToken.all(in: prompt.text)
    let place = history[claude.session]!.received.count
    history[claude.session]!.received += tokens
    if prompt.changed { history[claude.session]!.changed.formUnion(place..<place + tokens.count) }
    note(claude) { launch in
      launch.submits.append((sim.now, prompt.text))
      for i in prompt.pastes { launch.pastes[i].submitted = true }
    }
    note(claude.session, "submit \(tokens.joined(separator: ","))")
    appendTranscript(claude, prompt.text)
    run(payload(claude, "UserPromptSubmit", ["prompt": .string(prompt.text)]), of: claude)
    workSoon(claude)
  }

  private func appendTranscript(_ claude: SimClaude, _ prompt: String) {
    let path = transcript(claude)
    let clock = sim.now - computer(of: claude.session).clockOffsetMs
    let line: JSON = [
      "type": "user", "isSidechain": false,
      "timestamp": .string(Date(timeIntervalSince1970: Double(clock) / 1000).ISO8601Format()),
      "message": ["role": "user", "content": .string(prompt)],
    ]
    let old = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    do {
      try SwitchboardTestSupport.write(old + line.text + "\n", to: path)
    } catch {
      sim.fail("can't write a transcript: \(error)")
    }
    written[path] = clock
  }

  /// Sets the timer of the claude's next own step, unless it runs already. A claude that doesn't take the step hangs
  /// until something else changes what it can do next.
  func workSoon(_ claude: SimClaude) {
    guard let pace, claude.next?.step != claude.ownStep else { return }
    guard let step = claude.ownStep else {
      claude.next = nil
      return
    }
    let (delay, happens) = pace.next(step, claude)
    let timer = number()
    claude.next = (step, timer)
    guard happens else { return }
    sim.send(on: .global(), after: delay, owner: nil) { [self] in
      guard self.claude(claude.session) === claude, claude.next?.timer == timer else { return }
      switch step {
      case .draw:
        claude.screen = .box
        claude.steps += 1
        workSoon(claude)
      case .start: reportStart(claude)
      case .submit: submit(claude)
      case .endTurn: endTurn(claude)
      }
    }
  }

  func endTurn(_ claude: SimClaude) {
    guard claude.inTurn, !claude.ending else { return }
    claude.inTurn = false
    claude.steps += 1
    note(claude.session, "Stop")
    run(payload(claude, "Stop", ["last_assistant_message": "Done."]), of: claude)
    workSoon(claude)
    promptIdleLater(claude)
  }

  /// Claude Code runs this hook once it has been idle for 60 seconds after a turn (see `IntegrationTests/ClaudeTests`).
  private func promptIdleLater(_ claude: SimClaude) {
    guard pace != nil else { return }
    let steps = claude.steps
    sim.send(on: .global(), after: 60, owner: nil) { [self] in
      guard self.claude(claude.session) === claude, claude.steps == steps, !claude.ending, claude.entered.isEmpty else {
        return
      }
      note(claude.session, "idle")
      run(payload(claude, "Notification", ["notification_type": "idle_prompt"]), of: claude)
    }
  }

  /// Ends the process. With `reports`, a claude that reported its start runs its SessionEnd hook first.
  func end(_ claude: SimClaude, reports: Bool) {
    let name = "\(claude.session)-claude"
    let computer = computer(of: claude.session)
    guard let pane = computer.panes[name], pane.claude === claude, !pane.dead else { return }
    claude.ending = true
    if reports, claude.reported { run(payload(claude, "SessionEnd", ["reason": "other"]), of: claude) }
    // The hook lets sbd run, and sbd can close the pane.
    guard computer.panes[name] === pane, pane.claude === claude, !pane.dead else { return }
    pane.lastText = claude.text
    pane.ends = sim.now
    pane.exitStatus = reports ? 0 : 1
    noteEnd(claude)
  }

  /// Notes that sbd ends the claude. A claude that sbd ends twice was stopped the first time.
  private func noteStop(_ claude: SimClaude) {
    note(claude) {
      $0.stoppedAt = $0.stoppedAt ?? sim.now
      $0.stops.append(sim.now)
    }
    sightings.append((claude.session, { [self] in noteEndSeen(claude.session, claude.launch - 1) }))
  }

  private func noteEnd(_ claude: SimClaude) {
    note(claude) { ($0.ended, $0.endScreen, $0.unsubmitted) = (sim.now, claude.screen, claude.unsubmitted) }
    note(claude.session, "exit at \(claude.screen) reported=\(claude.reported)")
  }

  /// sbd lists the panes, so its answer shows the end of each session's last claude. sbd sees that end only when it
  /// installs a snapshot that shows it.
  private func noteRead(of computer: SimComputer) {
    for id in history.keys where self.computer(of: id) === computer {
      guard let last = history[id]!.launches.indices.last, history[id]!.launches[last].ended != nil else { continue }
      sightings.append((id, { [self] in endsRead[id] = last }))
    }
  }

  /// Notes each end that a list of the panes showed sbd, at the first moment that the snapshot that sbd reads shows
  /// that pane dead. sbd installs a read later than it gets the answer. It then drops a read that began before it
  /// changed a pane, and it shows a claude as running whose SessionStart it heard after the read began. It reads no
  /// snapshot of a host from another connection than the link's current one.
  func noteInstalledEnds(in service: Service?) {
    guard let service, !endsRead.isEmpty else { return }
    for (id, launch) in endsRead {
      guard launch == history[id]!.launches.count - 1 else {
        endsRead[id] = nil
        continue
      }
      guard service.snapshot(of: id)?.panes[Service.paneName(id, .claude)]?.dead == true else { continue }
      noteEndSeen(id, launch)
      endsRead[id] = nil
    }
  }

  private func noteEndSeen(_ session: String, _ launch: Int) {
    if history[session]!.launches[launch].endSeen == nil { history[session]!.launches[launch].endSeen = sim.now }
  }

  /// Takes what the commands since the last call showed. The result applies what `uses` accepts, by the session that
  /// it is about, because sbd used that part of the answer.
  func takeSightings() -> (_ uses: (String) -> Bool) -> Void {
    let seen = sightings
    sightings = []
    return { uses in for sighting in seen where uses(sighting.session) { sighting.show() } }
  }

  /// Runs `body`, which runs a command that `sbd` sent. A host can run the command later, while its caller still waits.
  func sent<T>(by sbd: SimSbd, onStateQueue: Bool, _ body: () -> T) -> T {
    let outer = sender
    sender = (sbd, onStateQueue)
    defer { sender = outer }
    return body()
  }

  // MARK: Commands

  /// The session that the command names by its tmux session, its folder, or its claude's pid, or nil when it names none.
  func session(in words: [String]) -> String? {
    let named = words.lazy.compactMap {
      $0.wholeMatch(of: #/(?:=|sb-|.*\/)?(s\d)(?:-claude(?::(?:\.%\d+)?)?)?/#)?.output.1
    }.first
    return named.map(String.init) ?? claudes.first { words.contains("\($0.pid)") }?.session
  }

  /// Notes what sbd asks tmux for, whether or not the command then runs. `Service.noteEarlyExit` holds a queue "once
  /// sbd began a paste during the launch", and a paste begins before sbd knows whether its commands work.
  func noteSent(_ executable: String, _ args: [String], to computer: SimComputer) {
    guard executable == computer.tmuxPath, args.count > 6, args[4] == "load-buffer",
      let claude = computer.panes[String(args[6].dropFirst("sb-".count))]?.claude
    else { return }
    note(claude) { $0.pasteBegan = true }
  }

  func run(_ executable: String, _ args: [String], input: Data?, on computer: SimComputer) -> CommandResult {
    switch executable {
    case computer.tmuxPath
    where args.starts(with: ["-S", "\(computer.sbFolder)/tmux.sock", "-f", "\(computer.sbFolder)/tmux.conf"]):
      return tmux(Array(args.dropFirst(4)), input: input, on: computer)
    case computer.claudePath where args == ["agents", "--json"]:
      let rows = computer.claudes.map { claude -> JSON in
        [
          "sessionId": .string(claude.conversation), "cwd": .string(computer.folder),
          "pid": .number(Double(claude.pid)), "status": claude.inTurn ? "busy" : "idle",
        ]
      }
      return answer(JSON.array(rows).text)
    case let path where ["git", "sim-git"].contains((path as NSString).lastPathComponent):
      return refuse("fatal: not a git repository (or any of the parent directories): .git", status: 128)
    default:
      return unknown(executable, args)
    }
  }

  func answer(_ text: String = "") -> CommandResult { CommandResult(status: 0, stdout: text, stderr: "") }

  func refuse(_ text: String, status: Int32 = 1) -> CommandResult {
    CommandResult(status: status, stdout: "", stderr: "\(text)\n")
  }

  func unknown(_ executable: String, _ args: [String]) -> CommandResult {
    sim.fail("the world does not model the command \(executable) \(args)")
    return refuse("unknown command", status: 97)
  }

  /// Runs the commands that `;` separates until one fails, as tmux does.
  private func tmux(_ args: [String], input: Data?, on computer: SimComputer) -> CommandResult {
    var output = ""
    for command in args.split(separator: ";").map(Array.init) {
      let one = tmuxCommand(command, input: input, on: computer)
      output += one.stdout
      guard one.status == 0 else { return CommandResult(status: one.status, stdout: output, stderr: one.stderr) }
    }
    return answer(output)
  }

  private func tmuxCommand(_ args: [String], input: Data?, on computer: SimComputer) -> CommandResult {
    let target = args.firstIndex(of: "-t").map { args[$0 + 1] } ?? ""
    let name = args.contains("-t") ? Self.sessionName(target) : nil
    // A target can name the id of the session's pane.
    let paneId = target.firstIndex(of: "%").map { target[$0...] }
    let pane = name.flatMap { computer.panes[$0] }.flatMap { paneId == nil || paneId! == "%\($0.id)" ? $0 : nil }
    if computer.panes.isEmpty, !["set-environment", "show-options", "set-option", "new-session"].contains(args[0]) {
      return refuse("no server running on \(computer.sbFolder)/tmux.sock")
    }
    switch args[0] {
    case "set-environment":
      if args.contains("-g") { return answer() }
      guard let pane, let i = args.firstIndex(of: "-u") else { return unknown("tmux", args) }
      pane.env[args[i + 1]] = nil
      return answer()
    case "show-environment":
      guard let pane, args.count == 3 else { return unknown("tmux", args) }
      return answer(pane.env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)\n" }.joined())
    case "show-options":
      if args.last == "terminal-features" { return answer("terminal-features[0] \(TerminalHost.hyperlinksFeature)\n") }
      // A tmux whose update-environment is empty copies no variable of an attached terminal.
      return args.last == "update-environment" ? answer() : unknown("tmux", args)
    case "set-option":
      return setOption(args, target, pane)
    case "list-panes":
      guard args == ["list-panes", "-a", "-F", TerminalHost.paneFormat] else { return unknown("tmux", args) }
      noteRead(of: computer)
      var lines = ""
      for (name, pane) in computer.panes.sorted(by: { $0.key < $1.key }) {
        guard let line = expand(args[3], of: pane, in: name) else { return unknown("tmux", args) }
        lines += "\(line)\n"
      }
      return answer(lines)
    case "new-session":
      return newSession(args, on: computer)
    case "respawn-pane":
      guard let pane, let name else { return refuse("can't find pane: \(paneId.map(String.init) ?? target)") }
      guard pane.dead || args.contains("-k") else {
        return refuse("respawn pane failed: pane \(name):0.0 still active")
      }
      endByForce(pane)
      pane.ends = nil
      pane.pid = pid()
      pane.claude = nil
      start(args, name: name, in: pane, on: computer)
      return answer()
    case "kill-session":
      guard let pane, let name else { return refuse("can't find session: \(name ?? "")") }
      endByForce(pane)
      computer.panes[name] = nil
      return answer()
    case "load-buffer":
      guard args.count == 4, args[1] == "-b", args[3] == "-", let input else { return unknown("tmux", args) }
      computer.buffers[args[2]] = String(decoding: input, as: UTF8.self)
      return answer()
    case "paste-buffer":
      if pane?.dead == true { return refuse("target pane has exited") }
      guard let pane, let i = args.firstIndex(of: "-b"), let text = computer.buffers.removeValue(forKey: args[i + 1])
      else {
        return refuse("can't find pane: \(name ?? "")")
      }
      if let claude = pane.claude, !pane.dead {
        note(claude) { $0.pasted += MessageToken.all(in: text) }
        note(claude.session, "paste \(MessageToken.all(in: text).joined(separator: ","))")
        if claude.screen == .box {
          claude.box += text
          claude.cleared = []
          let paste = SimHistory.Paste(
            t: sim.now, text: text, decided: sim.running?.due ?? sim.now,
            readEmpty: sim.running.map { claude.emptyBoxReaders.contains($0.number) } ?? false)
          note(claude) { $0.pastes.append(paste) }
        }
      }
      return answer()
    case "send-keys" where args.last == "Enter":
      guard let pane else { return refuse("can't find pane: \(name ?? "")") }
      guard let claude = pane.claude else { return answer() }
      if pane.dead {
        note(claude) { for i in $0.pastes.indices where $0.pastes[i].inBox { $0.pastes[i].enteredTooLate = true } }
      } else {
        pressEnter(claude)
      }
      return answer()
    case "capture-pane":
      guard let pane else { return refuse("can't find pane: \(name ?? "")") }
      if let claude = pane.claude, !pane.dead {
        let screen = claude.screen
        // The job that sent the command reads the answer. A host can run the command inside another job.
        let reader = sim.running?.number
        let isEmpty = screen == .box && claude.box.isEmpty
        sightings.append(
          (
            claude.session,
            { [self] in
              if let reader {
                if isEmpty { claude.emptyBoxReaders.insert(reader) } else { claude.emptyBoxReaders.remove(reader) }
              }
              note(claude) {
                if screen == .trust { ($0.trustRead, $0.boxRead) = (true, nil) }
                if screen == .box, $0.boxRead == nil { $0.boxRead = sim.now }
              }
            }
          ))
      }
      return answer(text(of: pane) + "\n")
    case "display-message":
      guard args.count == 5, args[1] == "-p", args[2] == "-t", let line = expand(args[4], of: pane, in: name ?? "")
      else { return unknown("tmux", args) }
      return answer("\(line)\n")
    default:
      return unknown("tmux", args)
    }
  }

  /// tmux ends the pane's program without a SIGTERM from sbd.
  private func endByForce(_ pane: SimPane) {
    guard !pane.dead, let claude = pane.claude else { return }
    noteStop(claude)
    noteEnd(claude)
  }

  /// tmux expands the name of the option as a format, and with `-F` the value too.
  private func setOption(_ args: [String], _ target: String, _ pane: SimPane?) -> CommandResult {
    let flags = args[1] == "-t" ? "" : args[1]
    let words = args.dropFirst(flags.isEmpty ? 3 : 4)
    guard ["", "-p", "-Fp", "-pu"].contains(flags), args.contains("-t"), words.count == (flags == "-pu" ? 1 : 2),
      let name = expand(words.first!, of: pane, in: Self.sessionName(target)),
      let value = flags == "-Fp" ? expand(words.last!, of: pane, in: Self.sessionName(target)) : words.last
    else { return unknown("tmux", args) }
    guard let pane else { return refuse("no such \(flags.isEmpty ? "session" : "pane"): \(target)") }
    guard name.hasPrefix("@") || name == "remain-on-exit-format" else { return refuse("invalid option: \(name)") }
    pane.options[name] = flags == "-pu" ? nil : value
    return answer()
  }

  func pressEnter(_ claude: SimClaude, byUser: Bool = false) {
    switch claude.screen {
    case .box:
      let changes = byUser && claude.box.contains(LifecycleRun.draft)
      var pastes: [Int] = []
      note(claude) { launch in
        for i in launch.pastes.indices where launch.pastes[i].inBox {
          launch.pastes[i].inBox = false
          (launch.pastes[i].entered, launch.pastes[i].changed) = ((sim.now, byUser), changes)
          pastes.append(i)
        }
      }
      if !claude.box.isEmpty { claude.entered.append(SimPrompt(text: claude.box, changed: changes, pastes: pastes)) }
      // The text of this paste was gone when its own Enter came.
      if !byUser { history[claude.session]!.cleared.formUnion(claude.cleared) }
      claude.box = ""
      claude.cleared = []
      workSoon(claude)
    case .trust:
      end(claude, reports: false)
    case .blank, .unknown:
      break
    }
  }

  /// Notes that sbd never gets the hook.
  func noteLost(_ hook: SimHook) { history[hook.session]!.hooks[hook.number].isLost = true }

  func clearBox(_ claude: SimClaude) {
    guard claude.screen == .box else { return }
    claude.cleared += MessageToken.all(in: claude.box)
    claude.box = ""
    note(claude) { for i in $0.pastes.indices { $0.pastes[i].inBox = false } }
  }

  private static func sessionName(_ target: String) -> String {
    String(target.drop { $0 == "=" }.prefix { $0 != ":" })
  }

  private func text(of pane: SimPane) -> String {
    pane.dead ? pane.lastText + "\nPane is dead (status \(pane.exitStatus))" : pane.claude?.text ?? "$ "
  }

  /// The format's value for the pane, or nil when the world doesn't know a part of it. tmux prints a missing pane's
  /// variables empty, apart from its own pid.
  private func expand(_ format: String, of pane: SimPane?, in session: String) -> String? {
    do {
      let known = try formats[format] ?? SimFormat(format)
      formats[format] = known
      return try known.expand { name in
        let value = Self.value(name, of: pane ?? SimPane(id: 0, pid: 0, sim), in: session)
        return pane == nil && value != nil && name != "pid" ? "" : value
      }
    } catch {
      return nil
    }
  }

  private static func value(_ variable: String, of pane: SimPane, in session: String) -> String? {
    switch variable {
    case "session_name": session
    case "pane_id": "%\(pane.id)"
    case "pane_pid": "\(pane.pid)"
    case "pane_dead": pane.dead ? "1" : "0"
    // Every program in the world ends by itself, or handles the SIGTERM.
    case "pane_dead_signal": ""
    case "pane_dead_status": pane.dead ? "\(pane.exitStatus)" : ""
    case "pane_start_command": pane.command.map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " ")
    case "pid": "999999"
    case "pane_title": ""
    case "session_attached", "pane_in_mode", "pane_input_off": "0"
    case "cursor_flag", "session_windows", "window_panes", "bracket_paste_flag": "1"
    case "cursor_x", "cursor_y": "2"
    default: variable.hasPrefix("@") ? pane.options[variable] ?? "" : nil
    }
  }

  private func newSession(_ args: [String], on computer: SimComputer) -> CommandResult {
    guard let s = args.firstIndex(of: "-s") else { return unknown("tmux", args) }
    let name = args[s + 1]
    guard computer.panes[name] == nil else { return refuse("duplicate session: \(name)") }
    let pane = SimPane(id: number(), pid: pid(), sim)
    computer.panes[name] = pane
    start(args, name: name, in: pane, on: computer)
    return answer()
  }

  /// Starts the command of `new-session` or `respawn-pane` in the pane, with the variables that its `-e` options set.
  private func start(_ args: [String], name: String, in pane: SimPane, on computer: SimComputer) {
    for (flag, value) in zip(args, args.dropFirst()) where flag == "-e" {
      let parts = value.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      pane.env[String(parts[0])] = String(parts[1])
    }
    // A restart without a command runs the last one again.
    let command = Self.command(of: args)
    if !command.isEmpty { pane.command = command }
    if pane.command.last?.contains("claude.sh") == true {
      guard let session = pane.env["SB_SESSION_ID"], name == "\(session)-claude" else {
        return sim.fail("\(name) starts claude for \(pane.env["SB_SESSION_ID"] ?? "no session")")
      }
      startClaude(session, in: pane, on: computer)
    } else if pane.command == ["/usr/bin/env", "true"] {
      pane.ends = sim.now + Self.idleCommandMs
      pane.exitStatus = 0
    }
  }

  /// About how long `/usr/bin/env true` runs. sbd can start claude in the pane before it ends.
  static let idleCommandMs: Int64 = 20

  /// The words after the options of `new-session` or `respawn-pane`.
  private static func command(of args: [String]) -> [String] {
    var words = args.dropFirst()
    while let flag = words.first, flag.hasPrefix("-") {
      words = words.dropFirst(["-d", "-E", "-k"].contains(flag) ? 1 : 2)
    }
    return Array(words)
  }
}
