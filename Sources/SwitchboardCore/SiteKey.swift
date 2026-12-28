import Foundation

/// Where a remote session runs: a host that config.json lists, or the box that a perSession host made for one
/// session.
public enum SiteKey: Hashable, Sendable {
  case host(String)
  case box(host: String, session: String)

  /// The host's name in config.json.
  public var host: String {
    switch self {
    case .host(let name), .box(let name, _): return name
    }
  }

  /// The site's folder below `Home.hostsFolder`. A host name holds no slash, so a box's folder is inside its
  /// host's folder and never equals another host's.
  public var folder: String {
    switch self {
    case .host(let name): return name
    case .box(let host, let session): return "\(host)/\(session)"
    }
  }
}

extension Session {
  /// The key of the site that the session runs at, or nil for this Mac. A session with a box record runs at its own
  /// box.
  public var siteKey: SiteKey? {
    host.map { box == nil ? .host($0) : .box(host: $0, session: id) }
  }
}

extension SessionSummary {
  /// The key of the site that the session runs at, as `Session.siteKey` gives it.
  public var siteKey: SiteKey? {
    host.map { box == nil ? .host($0) : .box(host: $0, session: id) }
  }
}
