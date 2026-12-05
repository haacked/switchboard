import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// The hosts in config.json of every test here: an ssh host, a shared hogli host, a perSession hogli host, and an
/// invalid host.
private let registryHosts: [String: JSON] = [
  "mini": ["kind": "ssh", "destination": .string(LinkBench.destination)],
  "devbox": ["kind": "hogli", "workspace": "devbox-haacked"],
  "boxes": ["kind": "hogli", "layout": "perSession"],
  "typo": ["kind": "hogli"],
]

private let boxKey = SiteKey.box(host: "boxes", session: "s1")

/// The registry that `Service.init` fills and that sbd adds to and removes from while it runs.
@Suite struct SiteRegistryTests {
  /// A perSession host has no destination, and an invalid host has no config, so neither gets a site at init.
  @Test(.timeLimit(.minutes(1)))
  func initRegistersOneHostSitePerLinkableHost() throws {
    try withHostService(hosts: registryHosts) { service, _ in
      let keys = Set(service.sites.keys)

      #expect(keys == [.host("mini"), .host("devbox")])
      #expect(service.sites.link(.host("mini"))?.destination == LinkBench.destination)
      #expect(service.sites.link(.host("devbox"))?.destination == "coder.devbox-haacked")
      for key in keys {
        let link = try #require(service.sites.link(key), "\(key)")
        #expect(service.sites.site(key)?.link === link, "\(key)")
        #expect(service.sites.queue(key) != nil, "\(key)")
        #expect(link.status.state == .disconnected, "\(key)")
      }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func addsAndRemovesASiteAtRuntime() throws {
    try withHostService(hosts: registryHosts) { service, _ in
      let config = try #require(service.config.hosts["boxes"])
      let before = Set(service.sites.keys)
      let mini = try #require(service.sites.site(.host("mini")))

      _ = service.sites.add(key: boxKey, config: config, destination: LinkBench.destination)
      defer { service.sites.link(boxKey)?.disconnect() }
      let added = Set(service.sites.keys)
      let link = try #require(service.sites.link(boxKey))
      #expect(added == before.union([boxKey]))
      #expect(service.sites.site(boxKey)?.link === link)
      #expect(service.sites.queue(boxKey) != nil)
      #expect(link.status.state == .disconnected)

      service.sites.remove(boxKey)

      #expect(Set(service.sites.keys) == before)
      #expect(service.sites.link(boxKey) == nil)
      #expect(service.sites.site(boxKey) == nil)
      #expect(service.sites.queue(boxKey) == nil)
      #expect(service.sites.site(.host("mini")) === mini)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func addingAHeldKeyKeepsItsSite() throws {
    try withHostService(hosts: registryHosts) { service, _ in
      let config = try #require(service.config.hosts["boxes"])
      let first = service.sites.add(key: boxKey, config: config, destination: LinkBench.destination)
      defer { service.sites.remove(boxKey) }

      let second = service.sites.add(key: boxKey, config: config, destination: "elsewhere")

      #expect(second === first)
      #expect(service.sites.link(boxKey)?.destination == LinkBench.destination)
    }
  }

  /// A request can still use a box's site when `rm` forgets the session, so the use that ends after the removal
  /// leaves no count and no idle time for the removed site.
  @Test(.timeLimit(.minutes(1)))
  func aUseThatEndsAfterTheBoxWasForgottenLeavesNothing() throws {
    try withHostService(hosts: registryHosts) { service, _ in
      let config = try #require(service.config.hosts["boxes"])
      let site = service.sites.add(key: boxKey, config: config, destination: LinkBench.destination)
      var session = Session(
        id: "s1", name: "s1", cwd: "~/posthog", branch: "feat", claudeSessionId: "", model: nil, created: 0)
      session.host = "boxes"
      session.box = Box(BoxRecord(workspace: "devbox-tester-feat"))
      try #require(session.siteKey == boxKey)
      let use = service.beginSiteUse(site)

      service.queue.sync { service.forgetBox(session) }
      service.endSiteUse(use)

      service.queue.sync {
        #expect(service.siteUses[boxKey] == nil)
        #expect(service.siteActiveAt[boxKey] == nil)
      }
      #expect(service.sites.site(boxKey) == nil)
    }
  }

  /// A removed site's link has no other owner, so an open link would keep its box running. The site takes mini's
  /// config, because a hogli site's link connects only while `coder list` shows its box running.
  @Test(.timeLimit(.minutes(1)))
  func removingASiteDisconnectsItsLink() throws {
    try withHostService(hosts: registryHosts) { service, _ in
      let config = try #require(service.config.hosts["mini"])
      let site = service.sites.add(key: boxKey, config: config, destination: LinkBench.destination)
      site.openLink(reason: .work)
      try #require(site.link.status.state != .disconnected)

      service.sites.remove(boxKey)

      #expect(site.link.status.state == .disconnected)
    }
  }

  /// An ssh connection to a stopped Coder box starts it, so a hogli site's link connects only while a read of
  /// `coder list` from the last 30 s shows the box running.
  @Test(.timeLimit(.minutes(1)))
  func aHogliSiteConnectsOnlyWhileAFreshReadShowsItsBoxRunning() throws {
    try withHostService(hosts: registryHosts) { service, _ in
      let site = try #require(service.sites.site(.host("devbox")))
      func listing(_ status: String) throws -> [CoderWorkspace] {
        try CoderWorkspace.parse(
          Data(
            #"[{"id": "w-1", "name": "devbox-haacked", "owner_name": "haacked", "latest_build": {"build_number": 2, "transition": "start", "status": "\#(status)"}}]"#
              .utf8))
      }
      func opens(_ read: CoderList.Read?) -> Bool {
        if let read { service.coderList.keep(read) }
        site.openLink(reason: .user)
        defer { site.link.disconnect() }
        return site.link.status.state != .disconnected
      }
      let now = nowMs()

      let withoutARead = opens(nil)
      let stale = opens(CoderList.Read(at: now - CoderList.freshMs, workspaces: try listing("running")))
      let stopped = opens(CoderList.Read(at: now, workspaces: try listing("stopped")))
      let failed = opens(CoderList.Read(at: now + 1, error: "coder list failed"))
      let fresh = opens(CoderList.Read(at: now + 2, workspaces: try listing("running")))

      #expect(!withoutARead)
      #expect(!stale)
      #expect(!stopped)
      #expect(!failed)
      #expect(fresh)
    }
  }

  /// Nothing would stop a listener whose key has no site, so `listen` refuses it before it makes a folder.
  @Test(.timeLimit(.minutes(1)))
  func aKeyWithoutASiteGetsNoListener() throws {
    try withHostService(hosts: registryHosts) { service, home in
      #expect(throws: (any Error).self) { try HostServer.listen(service: service, key: .host("boxes")) }
      #expect(!FileManager.default.fileExists(atPath: "\(home.hostsFolder)/boxes"))
    }
  }

  /// A second listen of a key stops the first listener before it binds, so the stop's unlink can't remove the new
  /// socket.
  @Test(.timeLimit(.minutes(1)))
  func aSecondListenOfAKeyKeepsTheNewSocket() throws {
    try withHostService(hosts: registryHosts) { service, home in
      let path = home.hostSocket(.host("mini"))
      try HostServer.listen(service: service, key: .host("mini")).run()
      try HostServer.listen(service: service, key: .host("mini")).run()

      close(try UnixSocket.connect(path: path, timeout: 5))
      service.sites.remove(.host("mini"))

      #expect(throws: (any Error).self) { close(try UnixSocket.connect(path: path, timeout: 5)) }
    }
  }

  /// The paths are the ones the plan fixes, not what `Home.hostSocket` returns, so a moved socket fails here. A box's
  /// socket is a folder deeper than a host's.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [(SiteKey.host("mini"), "hosts/mini/sbd.sock"), (boxKey, "hosts/boxes/s1/sbd.sock")])
  func aRemovedSiteStopsItsListener(key: SiteKey, socket: String) throws {
    try withHostService(hosts: registryHosts) { service, home in
      if case .box = key {
        let config = try #require(service.config.hosts["boxes"])
        _ = service.sites.add(key: key, config: config, destination: LinkBench.destination)
      }
      defer { service.sites.link(key)?.disconnect() }
      let path = "\(home.path)/\(socket)"
      _ = try HostServer.listen(service: service, key: key)
      let listening = try UnixSocket.connect(path: path, timeout: 5)
      close(listening)

      service.sites.remove(key)

      #expect(throws: (any Error).self) { close(try UnixSocket.connect(path: path, timeout: 5)) }
    }
  }

  /// A running listener's accept thread waits in accept, and it closes the socket after the stop wakes it. A second
  /// name for the socket file outlives the unlink, so a connect through it shows whether the socket still listens.
  @Test(.timeLimit(.minutes(1)))
  func aRemovedSiteStopsItsRunningListener() throws {
    try withHostService(hosts: registryHosts) { service, home in
      let path = home.hostSocket(.host("mini"))
      let alias = "\(home.path)/alias.sock"
      try HostServer.listen(service: service, key: .host("mini")).run()
      try #require(link(path, alias) == 0, "\(String(cString: strerror(errno)))")
      close(try UnixSocket.connect(path: alias, timeout: 5))

      service.sites.remove(.host("mini"))

      #expect(throws: (any Error).self) { close(try UnixSocket.connect(path: path, timeout: 5)) }
      let closed = waitUntil(seconds: 5) {
        guard let fd = try? UnixSocket.connect(path: alias, timeout: 1) else { return true }
        close(fd)
        return false
      }
      #expect(closed, "the listener still accepts after its site was removed")
    }
  }

  /// No session has a box record before stage 4, so every session on a host keeps the key of that host, whether
  /// or not the registry holds a site for it.
  @Test(.timeLimit(.minutes(1)), arguments: ["mini", "devbox", "boxes", "gone"])
  func aSessionWithoutABoxHasItsHostsKey(host: String) throws {
    var session = Session(id: "s1", name: "s1", cwd: "/srv/repo", claudeSessionId: "u-s1", created: 5)
    session.host = host

    #expect(session.siteKey == .host(host))
  }
}
