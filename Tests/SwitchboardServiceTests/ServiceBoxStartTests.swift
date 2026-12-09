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
      #expect(waitUntil(seconds: 10) { service.queue.sync { service.siteStates[site.key]?.boxStart.failures == 1 } })
      let start = service.queue.sync { service.siteStates[site.key]?.boxStart }

      #expect(runs.all == [["devbox:start", "@tester", "--region", "us-east-1"]])
      #expect(start?.running == false)
      #expect(
        start?.error == "hogli exited 0, but coder list shows devbox-tester as stopped", "\(String(describing: start))")
      #expect(start?.retryAt != nil)
      #expect(site.link.status.state == .disconnected)
    }
  }
}

/// sbd runs hogli in the folder of its manifest, because hogli finds `devbox:start` by walking up from its working
/// folder and launchd starts sbd in /.
@Suite struct BoxToolsManifestTests {
  private func checkout() throws -> (root: URL, hogli: String) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hogli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
    try "".write(to: root.appendingPathComponent("hogli.yaml"), atomically: true, encoding: .utf8)
    let hogli = root.appendingPathComponent("bin/hogli").path
    FileManager.default.createFile(atPath: hogli, contents: Data("#!/bin/sh\n".utf8))
    return (root, hogli)
  }

  @Test func itFindsTheManifestAboveTheExecutable() throws {
    let (root, hogli) = try checkout()
    defer { try? FileManager.default.removeItem(at: root) }

    #expect(
      try BoxTools.manifestFolder(of: hogli, environment: [:]).map(real)
        == real(root.path))
  }

  @Test func itFollowsALinkToTheCheckout() throws {
    let (root, hogli) = try checkout()
    let links = FileManager.default.temporaryDirectory.appendingPathComponent("links-\(UUID().uuidString)")
    defer {
      try? FileManager.default.removeItem(at: root)
      try? FileManager.default.removeItem(at: links)
    }
    try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
    let link = links.appendingPathComponent("hogli").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: hogli)

    #expect(try BoxTools.manifestFolder(of: link, environment: [:]).map(real) == real(root.path))
  }

  @Test func hogliManifestNeedsNoFolder() throws {
    let (root, _) = try checkout()
    defer { try? FileManager.default.removeItem(at: root) }
    let manifest = root.appendingPathComponent("hogli.yaml").path

    #expect(try BoxTools.manifestFolder(of: "/usr/bin/true", environment: ["HOGLI_MANIFEST": manifest]) == nil)
  }

  /// hogli refuses a `HOGLI_MANIFEST` that names no file, so the check refuses it too.
  @Test(arguments: ["/no-such-folder/hogli.yaml", "/usr/bin"])
  func aHogliManifestThatIsNoFileThrows(manifest: String) {
    #expect(throws: (any Error).self) {
      try BoxTools.manifestFolder(of: "/usr/bin/true", environment: ["HOGLI_MANIFEST": manifest])
    }
  }

  /// PostHog's bin/hogli finds its checkout from the path that it was run by, so sbd runs the link's target.
  @Test(.timeLimit(.minutes(1)))
  func hogliRunsAtTheRealPathOfALink() throws {
    let (root, hogli) = try checkout()
    let links = FileManager.default.temporaryDirectory.appendingPathComponent("links-\(UUID().uuidString)")
    defer {
      try? FileManager.default.removeItem(at: root)
      try? FileManager.default.removeItem(at: links)
    }
    try "#!/bin/bash\nprintf %s \"${BASH_SOURCE[0]}\"\n".write(toFile: hogli, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hogli)
    try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
    let link = links.appendingPathComponent("hogli").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: hogli)
    var config = Config()
    config.hogli = link

    let ran = try BoxTools.real(config).start(["devbox:start"])

    #expect(ran.status == 0, "\(ran.stderr)")
    #expect(ran.stdout == real(hogli), "\(ran.stdout)")
  }

  @Test func anExecutableOutsideACheckoutThrows() {
    #expect(throws: (any Error).self) { try BoxTools.manifestFolder(of: "/usr/bin/true", environment: [:]) }
  }

  private func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
}
