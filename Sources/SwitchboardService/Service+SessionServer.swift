import Foundation
import SwitchboardCore

/// The MCP server of an extension with `sessionMcp`, in the launches of the sessions that start from its items.
extension Service {
  /// The arguments that give the session its item's server, or none. The entry never holds a credential, and the session
  /// signs in itself. sbd's state queue can call this, so it must not wait for a sign-in or for the Keychain.
  func sessionServerArgs(_ session: Session) -> [String] {
    guard session.kind == .work, session.host == nil, let id = session.item?.value.source,
      let source = extensions.sources[id], source.isApproved, source.manifest.sessionMcp
    else { return [] }
    let name = Self.sessionServerName(id)
    guard !mcp.contains(where: { $0.name == name }) else {
      logLine("a session doesn't get the server of the extension \(id), because mcpServers has its own \(name)")
      return []
    }
    let server = source.manifest.server
    guard
      let entry = Self.sessionServerEntry(
        url: server.url.absoluteString, clientId: server.oauth?.clientId, callbackPort: server.oauth?.callbackPort)
    else {
      logLine("a session doesn't get the server of the extension \(id), because its URL or client id holds ${")
      return []
    }
    return ["--mcp-config", JSON.object(["mcpServers": [name: entry]]).text]
  }

  /// An id can't hold `_`, so two extensions never get one name.
  private static func sessionServerName(_ id: String) -> String {
    "ext_" + id.replacingOccurrences(of: ".", with: "_")
  }

  /// nil when a value holds `${`, because Claude Code would replace it with a variable of the session's environment.
  static func sessionServerEntry(url: String, clientId: String?, callbackPort: Int?) -> JSON? {
    guard !url.contains("${"), clientId?.contains("${") != true else { return nil }
    var entry: [String: JSON] = ["type": "http", "url": .string(url)]
    if let clientId {
      var client: [String: JSON] = ["clientId": .string(clientId)]
      client["callbackPort"] = callbackPort.map { .number(Double($0)) }
      entry["oauth"] = .object(client)
    }
    return .object(entry)
  }
}
