import Foundation
import TestHomes
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// The formats of tmux that the simulated one prints, and the pane that sbd restarts by them.
@Suite(.timeLimit(.minutes(2))) struct LifecycleFormatTests {
  /// What sbd does to a pane that is free, and to one that isn't.
  private static let replacing = TerminalHost.respawnArgs("=a:", ["sleep 60"], replacing: true)[4]
  private static let formats = [
    TerminalHost.paneFormat, TerminalHost.cursorFormat, TerminalHost.brokenFormat, replacing,
    TerminalHost.respawnArgs("=a:", [])[5], "session#{session_name} entered#{@sb-entered}",
    "#{?pane_dead_signal,signal #{pane_dead_signal},status #{pane_dead_status}}", "a##b#,c#}d",
  ]

  private func expand(_ format: String, _ pane: [String: String]) throws -> String {
    try SimFormat(format).expand { pane[$0] }
  }

  private static let running = [
    "pane_dead": "0", "pane_pid": "7", "pane_start_command": "\"sleep 60\"", "@sb-starting": "",
  ]

  /// The variables of a pane that has another value for some of them, and whether sbd may start a program there.
  @Test(arguments: [
    ([:], broken: "0", free: false),
    (["pane_dead": "1"], "0", true),
    (["pane_start_command": "/usr/bin/env true"], "0", true),
    (["pane_start_command": "\"/usr/bin/env true\""], "0", false),
    (["pane_pid": "-1"], "1", false),
    (["pane_pid": ""], "0", false),
    (["pane_pid": "", "@sb-starting": "1"], "1", false),
    (["pane_pid": "", "@sb-starting": "1", "pane_dead": "1"], "0", true),
    (["pane_pid": "", "@sb-starting": "0"], "0", false),
  ])
  func aFormatReadsThePane(_ change: [String: String], broken: String, free: Bool) throws {
    let pane = Self.running.merging(change) { $1 }
    #expect(try expand(TerminalHost.brokenFormat, pane) == broken)
    #expect(try expand(Self.replacing, pane) == (free ? "@sb-starting" : "the pane runs another program"))
  }

  @Test(arguments: [
    "#{nope}", "#{?pane_dead,#{nope},b}", "#{?nope,a,b}", "#{?pane_dead,a}", "#{!:1}", "#{==:1}", "#{=5:pane_pid}",
    "#{pane_pid", "#S", "#", "#(date)", "%H",
  ])
  func aFormatWithAPartThatTheWorldDoesNotModelFails(_ format: String) {
    #expect(throws: SimFormat.Unknown.self) { try expand(format, Self.running) }
  }

  /// The simulated tmux prints what this Mac's tmux prints for each format of sbd, apart from the numbers.
  @Test func theFormatsPrintWhatTmuxPrints() throws {
    let home = Home(path: try TestHome.make())
    let real = try TerminalHost(home: home, config: Config())
    defer { _ = try? TestHome.reap(home.path) }
    let printed = try print(with: real)
    let simulated = try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      let printed = try print(with: run.service!.mac.terminals()) { run.advance(seconds: 1) }
      #expect(sim.harnessErrors == [])
      return printed
    }
    #expect(simulated == printed)
  }

  private func print(with terminals: TerminalHost, wait: () -> Void = {}) throws -> [String] {
    try terminals.create("a", cwd: "/tmp", env: [:], command: "sleep 60")
    try #expect(terminals.createIdle("b", cwd: "/tmp", env: [:], message: "waiting"))
    wait()
    try #require(waitUntil(seconds: 10) { terminals.hasExited("b") })
    return try ["a", "b", "c"].flatMap { name in
      // tmux 3.8 prints no pid for a pane whose program exited, and the world prints one as earlier versions do.
      try Self.formats.filter { name != "b" || $0 != TerminalHost.cursorFormat }.map { format in
        let line = try terminals.run(["display-message", "-p", "-t", "=\(name):", format])
        // The world has no title, and no real cursor.
        return line.replacing(#/\t[^\t]*\n$/#, with: "\n").replacing(#/^([abc]?)\t\d*\t/#) { "\($0.output.1)\t" }
          .replacing(#/cursor \d \d+/#, with: "cursor").replacing(#/ x\d+/#, with: "").replacing(#/paste\d/#, with: "")
          .replacing(#/\d{3,}/#, with: "N").replacing(#/%\d+/#, with: "%N")
      }
    }
  }

  // MARK: The restart of a pane

  /// sbd can start claude while the command of the idle pane still runs.
  @Test(arguments: [0, 1]) func aStartReplacesTheIdleCommandAndNoOther(seconds: Double) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      let terminals = run.service!.mac.terminals()
      try #expect(terminals.createIdle("x", cwd: "/tmp", env: [:], message: "waiting"))
      #expect(!terminals.hasExited("x"))
      #expect(terminals.isDead("x") == true)
      run.advance(seconds: seconds)
      #expect(terminals.hasExited("x") == (seconds > 0))

      try terminals.respawn("x", cwd: "/tmp", env: [:], command: "sleep 60")
      #expect(terminals.isDead("x") == false)
      let pid = terminals.panePid("x")
      #expect(try !terminals.createIdle("x", cwd: "/tmp", env: [:], message: "waiting"))
      let error = #expect(throws: APIError.self) {
        try terminals.run(TerminalHost.respawnArgs("=x:", ["true"], replacing: true))
      }
      #expect(error?.description.contains("invalid option: the pane runs another program") == true)
      #expect(throws: APIError.self) { try terminals.respawn("x", cwd: "/tmp", env: [:], command: "true") }
      #expect(terminals.panePid("x") == pid)
      #expect(sim.harnessErrors == [])
    }
  }

  @Test func aTargetWithTheIdOfAnotherPaneNamesNone() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      let terminals = run.service!.mac.terminals()
      try terminals.create("x", cwd: "/tmp", env: [:])
      let id = try terminals.run(["display-message", "-p", "-t", "=x:", "#{pane_id}"]).trimmingCharacters(in: .newlines)
      try terminals.run(["set-option", "-p", "-t", "=x:.\(id)", "@a", "1"])
      #expect(throws: APIError.self) { try terminals.run(["set-option", "-p", "-t", "=x:.\(id)9", "@a", "1"]) }
      #expect(sim.harnessErrors == [])
    }
  }
}
