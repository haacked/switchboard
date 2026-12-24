import Foundation
import SwitchboardCore

/// The requests behind `sb ext`.
extension Service {
  static let extensionsRefusal =
    "a session can't add, change, or approve an extension. Run sb ext in your own terminal"
  #if os(Linux)
    static let unplacedExtensionRefusal =
      "sbd can't tell on Linux whether a session sent this, so it can't add, change, or approve an extension"
  #endif

  /// Runs off the state queue, because it reads files and the Keychain. sbd can't tell the user's terminal from a
  /// process that left its session, so a change needs only that sbd doesn't find the sender in a session.
  func extensionRequest(_ op: String, _ args: JSON, sender: Sender) throws -> JSON {
    if op == "extensions" { return try JSON(encoding: extensions.infos()) }
    switch sender {
    case .sbd, .app: break
    case .unverified:
      // Linux gives sbd no audit token, so every session's request is unverified there.
      #if os(Linux)
        throw APIError(Self.unplacedExtensionRefusal)
      #else
        break
      #endif
    case .session, .web: throw APIError(Self.extensionsRefusal)
    }
    if op == "extension-add" {
      guard let path = args["path"]?.string, path.hasPrefix("/") else {
        throw APIError("extension-add needs the absolute path of a manifest file")
      }
      return try JSON(encoding: extensions.add(path: path, save: saveExtension))
    }
    let id = args["id"]?.string ?? ""
    switch op {
    case "extension-rm":
      try extensions.remove(id, save: saveExtension)
      return ["removed": .string(id)]
    case "extension-enable":
      guard let enabled = args["enabled"]?.bool else { throw APIError("enabled is true or false") }
      return try JSON(encoding: extensions.enable(id, enabled, save: saveExtension))
    case "extension-approve":
      guard let permissions = args["permissions"]?.string else {
        throw APIError("extension-approve needs the hash of the permissions that you saw")
      }
      return try JSON(encoding: extensions.approve(id, permissions: permissions, save: saveExtension))
    case "extension-settings":
      guard let values = args["values"]?.object, !values.isEmpty else {
        throw APIError("extension-settings needs values, an object of settings")
      }
      return try JSON(encoding: extensions.set(id, values, save: saveExtension))
    default:
      throw APIError("unknown request \(op)")
    }
  }

  /// Writes the extension's entry into config.json's `extensions.installed`, or removes it for nil. The state queue
  /// runs every write of config.json, so no two of them lose each other's change.
  private func saveExtension(_ id: String, _ entry: InstalledExtension?) throws {
    let entry = try entry.map { try JSON(encoding: $0) }
    try queue.sync {
      try updateSection("extensions", saving: id) { section in
        guard var installed = (section["installed"] ?? [:]).object else {
          throw APIError("config.json's extensions.installed isn't a JSON object, so sbd can't save \(id) there")
        }
        installed[id] = entry
        section["installed"] = .object(installed)
      }
    }
  }
}
