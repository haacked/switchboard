import Foundation
import SwitchboardCore

/// The requests that browse the marketplaces, show and install what they or a local file offer, and order the
/// extensions.
extension Service {
  /// Runs off the state queue, because it waits on GitHub.
  func marketplaceRequest(_ op: String, _ args: JSON, sender: Sender) throws -> JSON {
    try requireExtensionSender(sender)
    switch op {
    case "extension-browse":
      let age = args["olderThan"]?.int
      guard age != nil || args["olderThan"] == nil else { throw APIError("olderThan is a whole number of ms") }
      return try JSON(encoding: marketplaces.listings(olderThan: age.map(Int64.init)))
    case "extension-preview":
      return try JSON(encoding: extensionOffer(args))
    case "extension-install":
      return try JSON(encoding: installExtension(args))
    case "extension-order":
      guard let ids = args["order"]?.strings else { throw APIError("extension-order needs order, a list of ids") }
      try extensions.setOrder(ids) { order in
        try queue.sync {
          try saveSetting(section: "extensions", "order", .array(order.map(JSON.string)))
        }
      }
      return ["order": .array(ids.map(JSON.string))]
    default:
      throw APIError("unknown request \(op)")
    }
  }

  private func extensionOffer(_ args: JSON) throws -> ExtensionOffer {
    if let data = try Self.extensionFile(args) { return try extensions.offer(data, from: nil) }
    let id = args["id"]?.string ?? ""
    let installed = extensions.installed(id)
    var marketplace: MarketplaceRef?
    if let given = args["marketplace"] {
      marketplace = try MarketplaceRef(given.string ?? "")
    } else {
      // An installed extension changes only from its own marketplace.
      marketplace = installed?.source?.marketplace
    }
    let source = try marketplaces.origin(of: id, in: marketplace)
    if let problem = ExtensionLibrary.problem(id, from: source.marketplace, over: installed) { throw problem }
    return try extensions.offer(try marketplaces.manifest(at: source.pin), from: source, as: id)
  }

  /// Installs only what the user saw. The request names the source, the bytes, and the permissions of an offer, and
  /// sbd reads all three again.
  private func installExtension(_ args: JSON) throws -> ExtensionInfo {
    guard let sha256 = args["sha256"]?.string else {
      throw APIError("extension-install needs sha256, the hash of the manifest that you saw")
    }
    guard let permissions = args["permissions"]?.string else {
      throw APIError("extension-install needs permissions, the hash of the permissions that you saw")
    }
    let approval = ExtensionLibrary.Approval(sha256: sha256, permissions: permissions)
    if let data = try Self.extensionFile(args) {
      let id = try extensions.manifest(data).id
      defer { retryLinks(of: id) }
      return try extensions.install(file: data, approval, save: saveExtension)
    }
    let id = args["id"]?.string ?? ""
    guard let source = args["source"].flatMap({ try? JSONCoding.convert($0, to: ExtensionOrigin.self) }) else {
      throw APIError("extension-install needs source, the whole source of the offer that you saw")
    }
    let before = extensions.installed(id)
    let origin = try marketplaces.origin(of: id, in: source.marketplace)
    guard origin == source else {
      throw APIError("the marketplace changed its entry of \(id) since you looked at it. Look at it again")
    }
    let data = try marketplaces.manifest(at: origin.pin)
    // An install that fails can load the extension again too.
    defer { retryLinks(of: id) }
    return try extensions.install(data, from: origin, as: id, approval, before: before, save: saveExtension)
  }

  /// The bytes of the request's `file`, or nil for a request about an extension of a marketplace. A `file` that sbd
  /// can't read never counts as none.
  private static func extensionFile(_ args: JSON) throws -> Data? {
    guard let file = args["file"] else { return nil }
    guard args["id"] == nil, args["source"] == nil, args["marketplace"] == nil else {
      throw APIError("the request names a file and an extension of a marketplace. Name one")
    }
    guard let data = file.string.flatMap({ Data(base64Encoded: $0) }) else {
      throw APIError("file isn't the bytes of a manifest in base64")
    }
    return data
  }
}
