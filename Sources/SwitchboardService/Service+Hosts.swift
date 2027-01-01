import Foundation
import SwitchboardCore

extension Service {
  /// Starts each link's next attempt when its time has come. `tick` calls it. A link runs ssh
  /// on its own queue, so this never waits for a host.
  func superviseHosts(now: Int64) {
    for site in sites.all.values { site.pollLink(now: now) }
  }

  /// One row for each host in config.json, valid or not, sorted by name. The tick reads `coder list` only while
  /// something wants a box, so this also starts a read when the last one is no longer fresh. The rows don't wait for
  /// it, because it can take `HostTimeouts.coderSeconds`.
  func hostStatuses() -> [HostStatus] {
    let now = nowMs()
    if config.hosts.values.contains(where: { $0.kind == .hogli && $0.layout == .shared }) {
      refreshCoderList(unlessFreshAt: now)
    }
    // A background read can replace the list's read between two rows, so every row takes the same one. The rows
    // take it after the claim, so a fresh read that made the claim refuse is the one they show.
    let read = coderList.read
    let valid = config.hosts.values.map { hostStatus($0, link: sites.link(.host($0.name)), read: read, now: now) }
    let invalid = config.invalidHosts.map {
      HostStatus(name: $0.key, kind: $0.value.kind?.rawValue, problem: $0.value.problem)
    }
    return (valid + invalid).sorted { $0.name < $1.name }
  }

  private func hostStatus(_ host: HostConfig, link: HostLink?, read: CoderList.Read?, now: Int64 = nowMs())
    -> HostStatus
  {
    let repos = host.repos.isEmpty ? nil : host.repos
    guard let link else {
      let boxes = entries.values.filter { $0.session.host == host.name && $0.session.box != nil }.count
      return HostStatus(
        name: host.name, kind: host.kind.rawValue, boxes: host.layout == .perSession && boxes > 0 ? boxes : nil,
        layout: host.layout.rawValue, repos: repos)
    }
    let status = link.status
    let key = SiteKey.host(host.name)
    let site = sites.site(key)
    let hogli = host.kind == .hogli
    let read = hogli ? read : nil
    return HostStatus(
      name: host.name, kind: host.kind.rawValue, destination: link.destination, link: status.state,
      since: status.since, failures: status.failures, retryAt: status.retryAt,
      error: status.error ?? site?.setupError ?? site?.reconcileError ?? read?.error
        ?? (hogli ? siteStates[key]?.boxStart.error : nil),
      box: host.workspace.flatMap { read?.status(of: $0) },
      boxReadAt: read.flatMap { $0.isFresh(now: now) ? nil : $0.at }, layout: host.layout.rawValue, repos: repos)
  }

  /// The config of the host with the name. It throws for a name that config.json does not list and for an invalid
  /// host.
  func hostConfig(_ name: String) throws -> HostConfig {
    if let host = config.invalidHosts[name] { throw APIError("\(name) is not usable: \(host.problem)") }
    guard let host = config.hosts[name] else { throw APIError("no host named \(name) in \(home.config)") }
    return host
  }

  /// The site of the host with the name. It throws for a name that config.json does not list, for an invalid host,
  /// and for a host with the perSession layout, whose sites are its boxes'.
  func hostSite(_ name: String) throws -> RemoteSite {
    _ = try hostConfig(name)
    guard let site = sites.site(.host(name)) else {
      throw APIError("\(name) gives each session its own box. Open a session with `sb open`")
    }
    return site
  }

  /// The site at the key. For a host's key it throws as `hostSite` does. It throws for a key that the registry
  /// lacks.
  func remoteSite(_ key: SiteKey) throws -> RemoteSite {
    if case .host(let name) = key { return try hostSite(name) }
    guard let site = sites.site(key) else { throw APIError("sbd has no site \(key.folder)") }
    return site
  }

  /// The machine of the host with the name. It never falls back to this Mac: it throws for a
  /// host that has no link, and the machine's commands fail while the link is not connected.
  func machine(onHost name: String) throws -> any Machine { try hostSite(name).link.machine }

  /// `hosts` and `host-disconnect`, on the state queue.
  func hostRequest(_ op: String, _ args: JSON) throws -> JSON {
    if op == "hosts" { return try JSON(encoding: hostStatuses()) }
    guard let name = args["host"]?.string else { throw APIError("\(op) needs a host") }
    let site = try hostSite(name)
    siteStates[site.key]?.boxStart.asked = nil
    site.link.disconnect()
    return try JSON(encoding: hostStatus(site.config, link: site.link, read: coderList.read))
  }

  /// `host-connect`, off the state queue, because a hogli host reads `coder list` first.
  func hostConnect(_ args: JSON) throws -> JSON {
    guard let name = args["host"]?.string else { throw APIError("host-connect needs a host") }
    let site = try queue.sync { try hostSite(name) }
    try connectForUser(site)
    return try queue.sync { try JSON(encoding: hostStatus(site.config, link: site.link, read: coderList.read)) }
  }

  /// Opens the link that the user asked for. A hogli host goes through `askForBox`, which starts a stopped box
  /// whatever `autoStart` says. It runs off the state queue.
  func connectForUser(_ site: RemoteSite) throws {
    if site.config.kind == .hogli {
      try askForBox(site)
    } else {
      queue.sync { site.openLink() }
    }
  }
}
