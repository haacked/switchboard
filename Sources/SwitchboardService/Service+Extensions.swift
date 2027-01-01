import Foundation
import SwitchboardCore

/// The requests behind `sb ext`.
extension Service {
  static let extensionsRefusal =
    "a session can't add, change, or approve an extension, or sign in to one. Run sb ext in your own terminal"

  /// Runs off the state queue, because it reads files and the Keychain.
  func extensionRequest(_ op: String, _ args: JSON, sender: Sender) throws -> JSON {
    if op == "extensions" {
      return try JSON(
        encoding: extensions.infos().map { info in
          var info = info
          info.updateAvailable = info.source.flatMap { marketplaces.hasUpdate(info.id, from: $0) }
          return info
        })
    }
    try requireExtensionSender(sender)
    if op == "extension-add" {
      guard let path = args["path"]?.string, path.hasPrefix("/") else {
        throw APIError("extension-add needs the absolute path of a manifest file")
      }
      let data = try ExtensionLibrary.file(at: path)
      let id = try extensions.manifest(data).id
      // An install that fails can load the extension again too.
      defer { retryLinks(of: id) }
      return try JSON(encoding: extensions.add(data, save: saveExtension))
    }
    let id = args["id"]?.string ?? ""
    // A change that fails can load the extension again too.
    defer { retryLinks(of: id) }
    switch op {
    case "extension-rm":
      if let force = args["force"], force.bool == nil { throw APIError("force is true or false") }
      return try removeExtension(id, force: args["force"]?.bool ?? false)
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

  /// `extension-rm`: ends the claims of the extension's guarded links, then removes the extension. While one of them
  /// remains, it changes nothing else and throws, unless `force` is true. `links` in the answer counts the records that
  /// it dropped. `claims` counts the ones of them whose claim can stay in the tracker, and is absent without one.
  private func removeExtension(_ id: String, force: Bool) throws -> JSON {
    // Any id can come from a request, so only an installed extension gets an engine.
    guard extensions.installed(id) != nil, let links = links(of: id) else {
      throw APIError("no extension \(id). sb ext lists the installed ones")
    }
    return try links.whileRemoving(tryingFor: 60) { remaining in
      var claims = 0
      let dropped = try extensions.remove(
        id, save: saveExtension,
        check: {
          claims = try remaining()
          guard claims == 0 || force else {
            let (what, them) = claims == 1 ? ("1 claim", "it") : ("\(claims) claims", "them")
            throw APIError(
              "sbd can't release \(what) of \(id) yet, so it removed nothing. It keeps trying. sb ext rm \(id) --force removes the extension now and leaves \(them) in the tracker"
            )
          }
        },
        dropLinks: { try dropLinks(of: id) })
      var answer: [String: JSON] = ["removed": .string(id), "links": .number(Double(dropped))]
      if claims > 0 { answer["claims"] = .number(Double(claims)) }
      return .object(answer)
    }
  }

  /// Writes the extension's entry into config.json's `extensions.installed`, or removes it and its place in the
  /// order for nil. The state queue runs every write of config.json, so no two of them lose each other's change.
  func saveExtension(_ id: String, _ entry: InstalledExtension?) throws {
    let entry = try entry.map { try JSON(encoding: $0) }
    try queue.sync {
      try updateSection("extensions", saving: id) { section in
        guard var installed = (section["installed"] ?? [:]).object else {
          throw APIError("config.json's extensions.installed isn't a JSON object, so sbd can't save \(id) there")
        }
        installed[id] = entry
        section["installed"] = .object(installed)
        if entry == nil, let order = section["order"]?.array {
          section["order"] = .array(order.filter { $0 != .string(id) })
        }
      }
    }
  }
}
