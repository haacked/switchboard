import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// A host's tmux that prints `screen` for `capture-pane` and `exit` for the dead pane's `display-message`. It appends
/// the arguments of each call to `args` in the folder that `body` gets. While that folder holds a file named `hang`,
/// a capture, a display, and a `clear-history` run until their timeout ends them.
private func withDeadPaneTmux(
  _ screen: String, exit: String = "status 1", _ body: (SiteBench, Service, String) throws -> Void
) throws {
  let folder = try makeShortTempFolder()
  defer { try? FileManager.default.removeItem(atPath: folder) }
  try Data(screen.utf8).write(to: URL(fileURLWithPath: "\(folder)/screen"))
  let hang = "if [ -f \(shellQuote("\(folder)/hang")) ]; then exec /bin/sleep 20; fi"
  let script = """
    #!/bin/sh
    printf '%s\\n' "$*" >>\(shellQuote("\(folder)/args"))
    case " $* " in
    *" capture-pane "*)
      \(hang)
      cat \(shellQuote("\(folder)/screen"))
      ;;
    *" display-message "*)
      \(hang)
      printf '%%1:%s\\n' \(shellQuote(exit))
      ;;
    *" clear-history "*)
      \(hang)
      ;;
    esac
    exit 0

    """
  try Data(script.utf8).write(to: URL(fileURLWithPath: "\(folder)/tmux"))
  chmod("\(folder)/tmux", 0o755)
  try withReadyService(host: ["tmux": .string("\(folder)/tmux")]) { b, service, _ in try body(b, service, folder) }
}

/// Makes the next read of the host get no answer: a command that its timeout ends, or a link that dropped.
private func makeUnanswered(_ shape: String, _ b: SiteBench, _ service: Service, folder: String) throws {
  if shape == "a dropped link" {
    service.sites.link(.host("mini"))?.disconnect()
  } else {
    try Data().write(to: URL(fileURLWithPath: "\(folder)/hang"))
    try b.set("short-timeouts", "")
  }
}

private let unansweredShapes = ["a read that its timeout ends", "a dropped link"]

/// The words of the last logged call of the tmux `command` after the command itself. The words before it select the
/// socket.
private func options(of command: String, _ folder: String) throws -> [String] {
  let log = try String(contentsOfFile: "\(folder)/args", encoding: .utf8)
  let line = try #require(log.split(separator: "\n").last { $0.contains(command) })
  return Array(line.split(separator: " ").map(String.init).drop { $0 != command }.dropFirst())
}

private func captureOptions(_ folder: String) throws -> [String] { try options(of: "capture-pane", folder) }

/// Stage 1 of the resume-failure plan: a session's site reads its dead Claude pane's screen and exit. On a host it
/// returns only what the host's tmux answered, so a read that got no answer never reads as an empty error or a
/// missing exit.
@Suite struct SessionSiteDeadPaneTests {
  @Test(.timeLimit(.minutes(1)), arguments: ["one error line\n", "two\nlines\n", "ends in blank lines\n\n\n", ""])
  func aHostsDeadScreenIsTheTextThatItsTmuxPrinted(screen: String) throws {
    try withDeadPaneTmux(screen) { _, service, _ in
      let site = try #require(service.sites.site(.host("mini")))

      #expect(try site.deadScreen("s1-claude") == screen)
    }
  }

  /// sbd clears the pane's scrollback before each respawn, and a failed program's output scrolls into it. So the
  /// capture starts at the first line of scrollback.
  @Test(.timeLimit(.minutes(1)))
  func aHostsDeadScreenAsksForTheWholeScrollback() throws {
    try withDeadPaneTmux("an error\n") { _, service, folder in
      let site = try #require(service.sites.site(.host("mini")))
      _ = try site.deadScreen("s1-claude")
      let options = try captureOptions(folder)
      let start = try #require(options.firstIndex(of: "-S"), "\(options)")

      #expect(options.dropFirst(start + 1).first == "-", "\(options)")
    }
  }

  /// Colors would reach the diagnosis as escape sequences.
  @Test(.timeLimit(.minutes(1)))
  func aHostsDeadScreenAsksForNoColors() throws {
    try withDeadPaneTmux("an error\n") { _, service, folder in
      let site = try #require(service.sites.site(.host("mini")))
      _ = try site.deadScreen("s1-claude")
      let options = try captureOptions(folder)

      #expect(!options.contains("-e"), "\(options)")
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: unansweredShapes)
  func aHostsDeadScreenReadThatGotNoAnswerThrowsHostUnread(shape: String) throws {
    try withDeadPaneTmux("an error\n") { b, service, folder in
      let site = try #require(service.sites.site(.host("mini")))
      try makeUnanswered(shape, b, service, folder: folder)

      #expect { try site.deadScreen("s1-claude") } throws: { isUnread($0) }
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["status 1", "status 127", "signal 9"])
  func aHostsExitTextIsWhatItsTmuxReported(exit: String) throws {
    try withDeadPaneTmux("an error\n", exit: exit) { _, service, _ in
      let site = try #require(service.sites.site(.host("mini")))

      #expect(try site.exitText("s1-claude") == exit)
    }
  }

  /// An exit read that got no answer must not read as a missing pane, which the MCP status shows as "unknown".
  @Test(.timeLimit(.minutes(1)), arguments: unansweredShapes)
  func aHostsExitTextReadThatGotNoAnswerThrowsHostUnread(shape: String) throws {
    try withDeadPaneTmux("an error\n") { b, service, folder in
      let site = try #require(service.sites.site(.host("mini")))
      try makeUnanswered(shape, b, service, folder: folder)

      #expect { try site.exitText("s1-claude") } throws: { isUnread($0) }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aHostsHistoryClearTargetsThePane() throws {
    try withDeadPaneTmux("an error\n") { _, service, folder in
      let site = try #require(service.sites.site(.host("mini")))
      try site.clearHistory("s1-claude")

      #expect(try options(of: "clear-history", folder) == ["-t", "=s1-claude:"])
    }
  }

  /// A clear that got no answer must not read as a cleared scrollback.
  @Test(.timeLimit(.minutes(1)), arguments: unansweredShapes)
  func aHostsHistoryClearThatGotNoAnswerThrowsHostUnread(shape: String) throws {
    try withDeadPaneTmux("an error\n") { b, service, folder in
      let site = try #require(service.sites.site(.host("mini")))
      try makeUnanswered(shape, b, service, folder: folder)

      #expect { try site.clearHistory("s1-claude") } throws: { isUnread($0) }
    }
  }
}
