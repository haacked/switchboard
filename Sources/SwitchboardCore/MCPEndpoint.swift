import Foundation

/// The URL of an MCP server.
public enum MCPEndpoint {
  /// Whether two endpoint URLs name the same endpoint: the scheme and the host in any case, a default port written or
  /// left out, and a path with or without a trailing slash. Any other difference counts.
  public static func same(_ a: String, _ b: String) -> Bool {
    func key(_ text: String) -> String? {
      guard var parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased() else { return nil }
      parts.scheme = scheme
      parts.host = parts.host?.lowercased()
      if parts.port == ["https": 443, "http": 80][scheme] { parts.port = nil }
      while parts.path.hasSuffix("/") { parts.path.removeLast() }
      return parts.string
    }
    guard let left = key(a) else { return a == b }
    return left == key(b)
  }
}
