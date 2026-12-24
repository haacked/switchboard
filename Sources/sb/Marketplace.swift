import Foundation
import SwitchboardCore

/// How long a request that reads marketplaces can take. sbd gives each call of gh 30 seconds.
private let readTimeout: TimeInterval = 90
/// An install reads GitHub twice and can also end a sign-in.
private let installTimeout = signOutTimeout + 60

/// `sb ext browse`: what each marketplace offers. It exits with 1 only when sbd could read none of them.
func browseExtensions(_ a: Args) {
  let result = call("extension-browse", timeout: readTimeout)
  let listings = decode(result, as: [MarketplaceListing].self)
  if a.json { printJSON(result) } else { listings.forEach(printListing) }
  if listings.allSatisfy({ $0.error != nil }) { exit(1) }
}

private func printListing(_ listing: MarketplaceListing) {
  if let error = listing.error { return warn("\(listing.marketplace.text): \(error)") }
  // The file writes its own name, which could otherwise look like another marketplace.
  printWrapped("\(listing.marketplace.text)  \(listing.name ?? "")".printable)
  for entry in listing.entries {
    printWrapped("  \(entry.id)  \(entry.name)  by \(entry.publisher)".printable)
    if !entry.description.isEmpty { printWrapped("    \(entry.description)".printable) }
  }
  for problem in listing.problems { printWrapped("  skipped \(problem)".printable) }
  if listing.entries.isEmpty && listing.problems.isEmpty { print("  no extensions") }
}

/// Whether the word of `sb ext add` is an extension's id. A file with that name wins, because `tickets.json` is also
/// a valid id.
func namesMarketplaceExtension(_ word: String) -> Bool {
  var isFolder: ObjCBool = false
  let isFile = FileManager.default.fileExists(atPath: word, isDirectory: &isFolder) && !isFolder.boolValue
  return !isFile && ExtensionManifest.idProblem(word) == nil
}

private enum Outcome {
  /// sbd's answer to the install. `wasCurrent` means that the same version was there, undamaged and approved.
  case installed(JSON, wasCurrent: Bool)
  /// The offer that needs a yes, with `--json` and without `--yes`.
  case offered(JSON)
  case refused
}

/// Previews the extension, asks on the terminal when the offer needs a review, and installs exactly that offer.
/// `before` is the installed extension.
private func install(_ id: String, from marketplace: String?, over before: ExtensionInfo?, _ a: Args) throws -> Outcome
{
  var args: [String: JSON] = ["id": .string(id)]
  if let marketplace { args["marketplace"] = .string(marketplace) }
  let answer = try client.call("extension-preview", args, timeout: readTimeout)
  let offer = try JSONCoding.convert(answer, to: ExtensionOffer.self)
  if offer.needsReview && !a.switches.contains("--yes") {
    if a.json { return .offered(answer) }
    let what = "\(offer.name) (\(offer.id)) \(before == nil ? "" : "to ")\(offer.version)"
    guard try isConfirmed(verb: before == nil ? "install" : "update", what.printable, review(offer, over: before))
    else { return .refused }
  }
  let installed = try client.call(
    "extension-install",
    [
      "id": .string(id), "source": answer["source"] ?? .null, "sha256": .string(offer.sha256),
      "permissions": .string(offer.permissionsHash),
    ], timeout: installTimeout)
  return .installed(installed, wasCurrent: before?.approved == true && before?.source == offer.source)
}

/// Where the offer comes from and what it can do, with what differs from the installed extension marked.
private func review(_ offer: ExtensionOffer, over before: ExtensionInfo?) -> String {
  // The manifest writes the description, which could otherwise look like the line of the publisher.
  var lines = offer.description.isEmpty ? [] : ["description: \(offer.description)"]
  if let new = offer.source {
    let old = before?.source
    let rows = [
      ("publisher", new.publisher, old?.publisher),
      ("marketplace", new.marketplace.text, old?.marketplace.text),
      ("repository", new.pin.repo, old?.pin.repo),
      ("path", new.pin.path, old?.pin.path),
      ("commit", new.pin.commit, old?.pin.commit),
    ]
    for (title, new, old) in rows {
      if let old, old != new {
        lines += ["\(title):", "  - \(old)", "  + \(new)"]
      } else {
        lines.append("\(title): \(new)")
      }
    }
  }
  if let approved = offer.approvedPermissions {
    lines += offer.permissions.lines(from: approved)
  } else if before != nil {
    lines.append("sbd has no approved permissions to compare these with, so this is the whole list.")
    // The rows above can have marks, so a line of the prompt must not start where a mark does.
    lines += offer.permissions.lines(from: offer.permissions)
  } else {
    lines += offer.permissions.lines
  }
  return lines.joined(separator: "\n").printableLines
}

private func installedExtensions() -> [ExtensionInfo] { decode(call("extensions"), as: [ExtensionInfo].self) }

private func show(_ installed: JSON, _ a: Args) {
  if a.json { printJSON(installed) } else { printExtension(decode(installed, as: ExtensionInfo.self)) }
}

/// `sb ext add <id>`.
func addFromMarketplace(_ id: String, _ a: Args) {
  let before = installedExtensions().first { $0.id == id }
  do {
    switch try install(id, from: a.values["--from"], over: before, a) {
    case .installed(let info, _): show(info, a)
    case .offered(let offer): printJSON(offer)
    case .refused: die("Not installed, so nothing changed.")
    }
  } catch {
    die("\(error)")
  }
}

/// `sb ext update <id>`. It installs the same version again too, which repairs a damaged manifest.
func updateExtension(_ id: String, _ a: Args) {
  guard let before = installedExtensions().first(where: { $0.id == id }) else {
    die("no extension \(id). sb ext lists the installed ones")
  }
  guard let source = before.source else {
    die("\(id) comes from a local file, so no marketplace updates it. sb ext add <file> replaces it")
  }
  do {
    switch try install(id, from: source.marketplace.text, over: before, a) {
    case .installed(_, wasCurrent: true) where !a.json: printWrapped("\(id) \(before.version) is up to date.".printable)
    case .installed(let info, _): show(info, a)
    case .offered(let offer): printJSON(offer)
    case .refused: die(notUpdated(before))
    }
  } catch {
    die("\(error)")
  }
}

private func notUpdated(_ e: ExtensionInfo) -> String { "\(e.id) is not updated and stays as it was." }

/// `sb ext update`: each extension whose marketplace has another version. One that the user refuses or that fails
/// doesn't stop the others, and `sb` then exits with 1. With `--json` it prints one object for each of them, which has
/// the `id` and one of `installed`, `offer`, and `error`.
func updateExtensions(_ a: Args) {
  let listings = decode(call("extension-browse", timeout: readTimeout), as: [MarketplaceListing].self)
  let extensions = installedExtensions()
  var results: [JSON] = []
  var isIncomplete = false
  for before in extensions {
    guard let source = before.source, before.updateAvailable != false else { continue }
    let id = before.id
    do {
      if before.updateAvailable == nil {
        guard let listing = listings.first(where: { $0.marketplace == source.marketplace }) else {
          warn("\(id) gets no updates: extensions.marketplaces doesn't name \(source.marketplace.text)")
          continue
        }
        throw APIError(listing.error ?? "sbd can't tell whether it has an update. Try again")
      }
      switch try install(id, from: source.marketplace.text, over: before, a) {
      case .installed(let info, _):
        if !a.json { show(info, a) }
        results.append(["id": .string(id), "installed": info])
      case .offered(let offer):
        results.append(["id": .string(id), "offer": offer])
      case .refused:
        warn(notUpdated(before))
        isIncomplete = true
      }
    } catch {
      warn("\(id): \(error)")
      results.append(["id": .string(id), "error": .string("\(error)")])
      isIncomplete = true
    }
  }
  if a.json {
    printJSON(.array(results))
  } else if results.isEmpty && !isIncomplete {
    print("No updates.")
  }
  if isIncomplete { exit(1) }
}
