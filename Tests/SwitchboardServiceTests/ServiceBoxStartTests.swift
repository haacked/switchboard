import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let devbox: [String: JSON] = ["devbox": ["kind": "hogli", "workspace": "devbox-tester"]]

/// `coder list` with `devbox-tester` in the status.
private func listing(_ status: String) throws -> [CoderWorkspace] {
  try CoderWorkspace.parse(
    Data(
      #"[{"id": "w-1", "name": "devbox-tester", "owner_name": "tester", "latest_build": {"build_number": 2, "transition": "start", "status": "\#(status)"}}]"#
        .utf8))
}

/// The argv of each hogli run, in order.
private final class Runs: @unchecked Sendable {
  private let lock = NSLock()
  private var argvs: [[String]] = []

  func add(_ argv: [String]) { lock.withLock { argvs.append(argv) } }
  var all: [[String]] { lock.withLock { argvs } }
}

/// A `Service` whose config.json lists the shared hogli host `devbox`, with the tools that `tools` makes.
private func withBoxService(
  tools: ((Config) -> BoxTools)? = nil, _ body: (Service, RemoteSite) throws -> Void
) throws {
  let home = Home(path: try makeShortTempFolder())
  defer { try? FileManager.default.removeItem(atPath: home.path) }
  let config: JSON = ["ssh": .string(LinkBench.stub), "hosts": .object(devbox)]
  try config.text.write(toFile: home.config, atomically: true, encoding: .utf8)
  let service =
    try tools.map { try Service(home: home, sbPath: "/usr/bin/true", boxTools: $0) }
    ?? Service(home: home, sbPath: "/usr/bin/true")
  defer { for link in service.sites.all.values.map(\.link) { link.disconnect() } }
  try body(service, try #require(service.sites.site(.host("devbox"))))
}

@Suite struct ServiceBoxStartTests {
  /// A `Service` that no one gave the tools runs no coder and no hogli, so a test can't reach a real devbox.
  @Test(.timeLimit(.minutes(1)))
  func aServiceWithoutToolsRefusesToReadOrStartABox() throws {
    try withBoxService { service, site in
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
    try withBoxService(tools: tools) { service, site in
      try service.askForBox(site)
      let deadline = Date().addingTimeInterval(10)
      var start = service.queue.sync { service.boxStarts[site.key] }
      while start?.failures != 1, Date() < deadline {
        Thread.sleep(forTimeInterval: 0.05)
        start = service.queue.sync { service.boxStarts[site.key] }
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
