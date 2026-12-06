import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let devbox: [String: JSON] = ["devbox": ["kind": "hogli", "workspace": "devbox-tester"]]

/// The argv of each hogli run, in order.
private final class Runs: @unchecked Sendable {
  private let lock = NSLock()
  private var argvs: [[String]] = []

  func add(_ argv: [String]) { lock.withLock { argvs.append(argv) } }
  var all: [[String]] { lock.withLock { argvs } }
}

@Suite struct ServiceBoxStartTests {
  /// A `Service` that no one gave the tools runs no coder and no hogli, so a test can't reach a real devbox.
  @Test(.timeLimit(.minutes(1)))
  func aServiceWithoutToolsRefusesToReadOrStartABox() throws {
    try withHostService(hosts: devbox) { service, _ in
      let site = try #require(service.sites.site(.host("devbox")))
      #expect(throws: (any Error).self) { try service.askForBox(site) }
      #expect(service.readCoderList().error?.contains("this process runs no coder or hogli") == true)
      #expect(site.link.status.state == .disconnected)
    }
  }

  /// sbd trusts the read of `coder list` after hogli, never hogli's exit status alone.
  @Test(.timeLimit(.minutes(1)))
  func hogliExitingZeroOpensNoLinkWhileCoderListShowsTheBoxStopped() throws {
    let runs = Runs()
    let tools: (Config) -> BoxTools = { _ in
      BoxTools(
        list: { try listing("stopped") },
        start: { argv in
          runs.add(argv)
          return CommandResult(status: 0, stdout: "Devbox 'devbox-tester' is running.\n", stderr: "")
        })
    }
    try withHostService(hosts: devbox, boxTools: tools) { service, _ in
      let site = try #require(service.sites.site(.host("devbox")))
      try service.askForBox(site)
      let deadline = Date().addingTimeInterval(10)
      var start = service.queue.sync { service.siteStates[site.key]?.boxStart }
      while start?.failures != 1, Date() < deadline {
        Thread.sleep(forTimeInterval: 0.05)
        start = service.queue.sync { service.siteStates[site.key]?.boxStart }
      }

      #expect(runs.all == [["devbox:start", "@tester", "--region", "us-east-1"]])
      #expect(start?.running == false)
      #expect(
        start?.error == "hogli exited 0, but coder list shows devbox-tester as stopped", "\(String(describing: start))")
      #expect(start?.retryAt != nil)
      #expect(site.link.status.state == .disconnected)
    }
  }
}
