import Foundation
import SwitchboardCore
import os

/// The marketplaces that config.json names. It reads their files and the manifests that they pin with `gh api`, and
/// keeps the last listing of each in memory. Every read waits on GitHub, so no caller holds a lock or runs on the
/// state queue.
final class Marketplaces: Sendable {
  /// Runs `gh api` with one path and answers how it exited. It throws only when gh can't start.
  typealias GitHubAPI = @Sendable (_ apiPath: String) throws -> CommandResult

  private struct Read {
    let listing: MarketplaceListing
    let beganAt: Int64
  }

  private let refs: [MarketplaceRef]
  private let gh: GitHubAPI
  private let reads = OSAllocatedUnfairLock<[MarketplaceRef: Read]>(initialState: [:])

  init(_ refs: [MarketplaceRef], gh: @escaping GitHubAPI) {
    self.refs = refs
    self.gh = gh
  }

  // MARK: Listings

  /// The listing of each marketplace, in config.json's order. It reads again each one whose last read is at least
  /// `age` ms old or failed, and with nil every one.
  func listings(olderThan age: Int64?) -> [MarketplaceListing] {
    let now = nowMs()
    let last = reads.withLock { $0 }
    let old = refs.filter { ref in
      guard let age, let read = last[ref], read.listing.error == nil else { return true }
      // The clock can go back, and a read from the future would then stay new for too long.
      return !(read.beganAt <= now && now - read.beganAt < age)
    }
    let new = Dictionary(zip(old, read(old)), uniquingKeysWith: { $1 })
    return refs.compactMap { new[$0] ?? last[$0]?.listing }
  }

  /// Reads the marketplaces at once.
  private func read(_ refs: [MarketplaceRef]) -> [MarketplaceListing] {
    let listings = OSAllocatedUnfairLock(initialState: [MarketplaceListing?](repeating: nil, count: refs.count))
    DispatchQueue.concurrentPerform(iterations: refs.count) { i in
      let listing = read(refs[i])
      listings.withLock { $0[i] = listing }
    }
    return listings.withLock { $0.compactMap { $0 } }
  }

  private func read(_ ref: MarketplaceRef) -> MarketplaceListing {
    let beganAt = nowMs()
    let listing: MarketplaceListing
    do {
      let data = try contents(ref.apiPath, ref.path, of: ref.repo, maxBytes: MarketplaceFile.maxBytes)
      listing = MarketplaceListing(
        marketplace: ref, file: try MarketplaceFile(text: Self.text(data, "the marketplace")))
    } catch {
      listing = MarketplaceListing(marketplace: ref, error: ExtensionManifest.plainError(error))
    }
    reads.withLock { reads in
      // A slow read can end after one that began later.
      if let last = reads[ref], last.beganAt > beganAt, last.beganAt <= nowMs() { return }
      reads[ref] = Read(listing: listing, beganAt: beganAt)
    }
    return listing
  }

  /// Whether the last listing of the extension's marketplace has another version than the installed one. nil when sbd
  /// has no listing of it. It reads only memory.
  func hasUpdate(_ id: String, from source: ExtensionOrigin) -> Bool? {
    guard let listing = reads.withLock({ $0[source.marketplace] })?.listing, listing.error == nil else { return nil }
    return listing.entries.contains { $0.id == id && $0.source != source.pin }
  }

  // MARK: One extension

  /// Where the extension comes from now. It reads the named marketplace again, or every marketplace for nil. It throws
  /// unless exactly one of them has the id.
  func origin(of id: String, in marketplace: MarketplaceRef?) throws -> ExtensionOrigin {
    if let problem = ExtensionManifest.idProblem(id) { throw APIError(problem) }
    let named = marketplace.map { name in refs.filter { $0 == name } } ?? refs
    if named.isEmpty, let marketplace {
      throw APIError("extensions.marketplaces of config.json doesn't name the marketplace \(marketplace.text)")
    }
    let listings = read(named)
    let found = listings.flatMap { listing in
      listing.entries.filter { $0.id == id }.map {
        ExtensionOrigin(marketplace: listing.marketplace, publisher: $0.publisher, pin: $0.source)
      }
    }
    guard let origin = found.first else {
      let why = listings.flatMap { listing in
        ([listing.error].compactMap { $0 } + listing.problems.filter { $0.hasPrefix("\(id): ") })
          .map { "\(listing.marketplace.text): \($0)" }
      }
      throw APIError((["sbd finds no extension \(id) in the marketplaces"] + why).joined(separator: ". "))
    }
    guard found.count == 1 else {
      let names = found.map(\.marketplace.text).joined(separator: " and ")
      throw APIError(
        "more than one marketplace offers \(id): \(names). Name one with --from, such as sb ext add \(id) --from \(origin.marketplace.text)"
      )
    }
    return origin
  }

  /// The exact bytes of the pinned manifest. It throws for a file with another SHA-256 than the pin's.
  func manifest(at pin: ExtensionPin) throws -> Data {
    let data = try contents(pin.apiPath, pin.path, of: pin.repo, maxBytes: ExtensionManifest.maxBytes)
    guard sha256Hex(data) == pin.sha256 else {
      throw APIError(
        "\(pin.path) of \(pin.repo) doesn't have the SHA-256 that the marketplace names, so sbd refuses it")
    }
    _ = try Self.text(data, pin.path)
    return data
  }

  /// The text of the bytes. It throws unless the text has exactly these bytes, so sbd parses what it hashed.
  static func text(_ data: Data, _ what: String) throws -> String {
    let text = String(decoding: data, as: UTF8.self)
    guard text.utf8.elementsEqual(data) else { throw APIError("\(what) isn't UTF-8 text") }
    return text
  }

  // MARK: GitHub

  private func contents(_ apiPath: String, _ path: String, of repo: String, maxBytes: Int) throws -> Data {
    let what = "can't read \(path) of \(repo)"
    let result: CommandResult
    do {
      result = try gh(apiPath)
    } catch {
      throw APIError(
        "\(what): \(ExtensionManifest.plainError(error)). Install the GitHub CLI, and run gh auth login")
    }
    // gh can exit with 0 after its time is up, and its output can then be cut.
    if result.timedOut { throw APIError("\(what): gh didn't answer in time") }
    guard result.status == 0 else {
      let text = [result.stderr, result.stdout].first { !$0.allSatisfy(\.isWhitespace) } ?? ""
      if result.status == 4 || text.contains("gh auth login") {
        throw APIError("\(what): gh isn't signed in to GitHub. Run gh auth login")
      }
      if text.contains("HTTP 404") { throw APIError("\(what): it isn't there, or your gh login can't see it") }
      let why = text.isEmpty ? "gh exited with status \(result.status)" : ExtensionManifest.plainError(APIError(text))
      throw APIError("\(what): \(why)")
    }
    do {
      return try GitHubContents.data(result.stdout, maxBytes: maxBytes)
    } catch {
      throw APIError("\(what): \(error)")
    }
  }
}
