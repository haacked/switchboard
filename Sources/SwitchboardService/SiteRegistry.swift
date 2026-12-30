import Foundation
import SwitchboardCore

/// The remote sites that sbd reaches, by key: each site with its link, the serial queue that its reconcile runs
/// on, and the listener on its socket. sbd adds and removes sites while it runs, so each member takes the lock.
/// No member calls a link, a site, or a listener while it holds the lock.
final class SiteRegistry: @unchecked Sendable {
  private struct Slot {
    let site: RemoteSite
    let queue: DispatchQueue
    var listener: Server?
  }

  private let ssh: String
  private let home: Home
  /// The read of `coder list` that each hogli site's link checks before it connects.
  private let coderList: CoderList
  private let runtime: ServiceRuntime
  private let lock = NSLock()
  private var slots: [SiteKey: Slot] = [:]

  init(ssh: String, home: Home, coderList: CoderList, runtime: ServiceRuntime) {
    self.ssh = ssh
    self.home = home
    self.coderList = coderList
    self.runtime = runtime
  }

  var keys: [SiteKey] { lock.withLock { Array(slots.keys) } }

  /// Each site by its key, as the registry holds them at the call.
  var all: [SiteKey: RemoteSite] { lock.withLock { slots.mapValues(\.site) } }

  func site(_ key: SiteKey) -> RemoteSite? { lock.withLock { slots[key]?.site } }

  func link(_ key: SiteKey) -> HostLink? { site(key)?.link }

  /// The serial queue that the site's reconcile runs on.
  func queue(_ key: SiteKey) -> DispatchQueue? { lock.withLock { slots[key]?.queue } }

  /// Adds a site for `key` whose link reaches `destination` over ssh, and returns it. The link starts
  /// disconnected, because an open ssh connection wakes a stopped devbox and keeps it running. A hogli site's ssh
  /// runs with CODER_SSH_DISABLE_AUTOSTART=true, so coder ssh never starts its box. A key that the registry holds
  /// keeps its site, and the call returns that site.
  @discardableResult
  func add(key: SiteKey, config: HostConfig, destination: String) -> RemoteSite {
    let environment =
      config.kind == .hogli
      ? ProcessInfo.processInfo.environment.merging(["CODER_SSH_DISABLE_AUTOSTART": "true"]) { $1 } : nil
    let link = HostLink(
      config: config, destination: destination, ssh: ssh, home: home, environment: environment, now: { nowMs() },
      work: runtime.work, runner: runtime.ssh)
    let made = Slot(
      site: RemoteSite(key: key, link: link, config: config, home: home, coderList: coderList, work: runtime.work),
      queue: DispatchQueue(label: "sbd.host.\(key.folder)"), listener: nil)
    return lock.withLock {
      if let held = slots[key] { return held.site }
      slots[key] = made
      return made.site
    }
  }

  /// Removes the site of `key`, disconnects its link, and stops its listener.
  func remove(_ key: SiteKey) {
    guard let slot = lock.withLock({ slots.removeValue(forKey: key) }) else { return }
    slot.listener?.stop()
    slot.site.link.disconnect()
  }

  /// Makes `server` the listener of `key`, and stops the listener that it replaces. It stops `server` and
  /// throws when the registry holds no site for `key`, because nothing would stop that listener later.
  func setListener(_ server: Server, for key: SiteKey) throws {
    let (held, replaced) = lock.withLock { () -> (Bool, Server?) in
      guard slots[key] != nil else { return (false, nil) }
      let previous = slots[key]?.listener
      slots[key]?.listener = server
      return (true, previous)
    }
    replaced?.stop()
    guard held else {
      server.stop()
      throw APIError("sbd has no site \(key.folder) to listen for")
    }
  }

  /// Stops the listener of `key`, if it has one.
  func stopListener(_ key: SiteKey) {
    let listener = lock.withLock { () -> Server? in
      let removed = slots[key]?.listener
      slots[key]?.listener = nil
      return removed
    }
    listener?.stop()
  }
}
