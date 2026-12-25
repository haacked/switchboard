import Foundation
import Testing
import os

@testable import SwitchboardCore
@testable import SwitchboardService

/// GitHub as `gh api` shows it, for a `Marketplaces`. It answers 404 for each path that no test serves.
final class FakeContents: @unchecked Sendable {
  static let notFound = CommandResult(
    status: 1, stdout: #"{"message":"Not Found","status":"404"}"#, stderr: "gh: Not Found (HTTP 404)\n")

  private let lock = NSLock()
  private var answers: [String: CommandResult] = [:]
  private var hooks: [String: () throws -> Void] = [:]
  private var log: [String] = []

  /// Every API path that gh got, oldest first.
  var calls: [String] { lock.withLock { log } }

  func answer(_ path: String, _ result: CommandResult) { lock.withLock { answers[path] = result } }

  func serve(_ path: String, _ data: Data) { answer(path, Self.file(data)) }

  /// Serves the manifest at the pin. `status` is how GitHub compares the pin's commit with the default branch.
  func serve(_ pin: ExtensionPin, _ data: Data, status: String = "behind") {
    serve(pin.apiPath, data)
    let answer: JSON = ["status": .string(status)]
    self.answer(pin.comparePath, CommandResult(status: 0, stdout: answer.text, stderr: ""))
  }

  /// Runs `hook` before the next answer for the path, without the lock, so the hook may send requests of its own.
  func beforeNext(_ path: String, _ hook: @escaping () throws -> Void) { lock.withLock { hooks[path] = hook } }

  func run(_ path: String) throws -> CommandResult {
    let hook = lock.withLock {
      log.append(path)
      return hooks.removeValue(forKey: path)
    }
    try hook?()
    return lock.withLock { answers[path] } ?? Self.notFound
  }

  /// What gh prints for a file, with the base64 in lines as GitHub sends it.
  static func file(_ data: Data) -> CommandResult {
    let content = data.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed]) + "\n"
    let answer: JSON = ["type": "file", "encoding": "base64", "content": .string(content)]
    return CommandResult(status: 0, stdout: answer.text, stderr: "")
  }
}

extension SampleExtension {
  static let commit = String(repeating: "0123456789", count: 4)

  /// The manifest's file. It is indented and ends with a line break, so a file that sbd writes from parsed JSON has
  /// other bytes.
  static func bytes(_ changes: [String: JSON] = [:]) -> Data { Data((json(changes).prettyText + "\n").utf8) }

  /// The manifest with a byte that no UTF-8 text has. Its text with a replacement character is a good manifest.
  static func notUTF8() -> Data {
    var data = bytes()
    data.replaceSubrange(data.range(of: Data("Open tickets.".utf8))!, with: [0x4F, 0xFF])
    return data
  }

  static func pin(
    _ data: Data, repo: String = repo, path: String = path, commit: String = commit
  ) throws -> ExtensionPin {
    try ExtensionPin(repo: repo, path: path, commit: commit, sha256: sha256Hex(data))
  }

  static func entry(_ pin: ExtensionPin, id: String = id, publisher: String = "Acme") -> JSON {
    [
      "id": .string(id), "name": "Tickets", "description": "Open tickets.", "publisher": .string(publisher),
      "source": [
        "repo": .string(pin.repo), "path": .string(pin.path), "commit": .string(pin.commit),
        "sha256": .string(pin.sha256),
      ],
    ]
  }

  static func file(_ entries: [JSON], name: String = "Example Marketplace") -> Data {
    let json: JSON = ["schema": 1, "name": .string(name), "extensions": .array(entries)]
    return Data(json.prettyText.utf8)
  }
}

/// The message of the error that the body throws, or nil when it throws none.
private func message(_ body: () throws -> Void) -> String? {
  do {
    try body()
    return nil
  } catch {
    return "\(error)"
  }
}

/// `Marketplaces` with a closure as gh. No test runs the real gh or reaches the network.
@Suite struct MarketplacesTests {
  private typealias Sample = SampleExtension

  private let github = FakeContents()

  private func marketplaces(_ refs: [MarketplaceRef] = [Sample.marketplace]) -> Marketplaces {
    let github = github
    return Marketplaces(refs) { try github.run($0) }
  }

  private static let signedOut = CommandResult(
    status: 4, stdout: "",
    stderr: "To get started with GitHub CLI, please run:  gh auth login\n")

  // MARK: The listing

  @Test func eachMarketplaceIsReadAtItsPathWithoutARef() throws {
    let refs = [MarketplaceRef.builtIn, Sample.marketplace, Sample.otherMarketplace]
    for ref in refs { github.serve(ref.apiPath, Sample.file([])) }

    let listings = marketplaces(refs).listings(olderThan: nil)

    #expect(
      github.calls.sorted() == [
        "repos/acme/switchboard-extensions/contents/marketplace.json",
        "repos/haacked/switchboard/contents/extensions/marketplace.json",
        "repos/umbrella/switchboard-extensions/contents/lists/marketplace.json",
      ])
    #expect(listings.map(\.marketplace) == refs)
    #expect(listings.allSatisfy { $0.error == nil })
  }

  @Test func aListingHoldsTheNameTheEntriesAndWhyOthersWereSkipped() throws {
    let pin = try Sample.pin(Sample.bytes())
    github.serve(Sample.marketplace.apiPath, Sample.file([Sample.entry(pin), ["id": "acme.bugs"]]))

    let listing = try #require(marketplaces().listings(olderThan: nil).first)

    #expect(listing.name == "Example Marketplace")
    #expect(listing.entries.map(\.id) == [Sample.id])
    #expect(listing.entries.first?.source == pin)
    #expect(listing.problems.count == 1)
    #expect(listing.problems.first?.contains("acme.bugs") == true, "\(listing.problems)")
    #expect(listing.error == nil)
  }

  /// `extension-browse` answers it as JSON.
  @Test func aListingSurvivesItsJSON() throws {
    let pin = try Sample.pin(Sample.bytes())
    github.serve(Sample.marketplace.apiPath, Sample.file([Sample.entry(pin)]))
    let listings = marketplaces([Sample.marketplace, Sample.otherMarketplace]).listings(olderThan: nil)

    let decoded = try JSONCoding.convert(listings, to: [MarketplaceListing].self)

    #expect(decoded.map(\.marketplace) == listings.map(\.marketplace))
    #expect(decoded.map(\.entries) == listings.map(\.entries))
    #expect(decoded.map(\.error) == listings.map(\.error))
  }

  @Test func aMarketplaceThatFailsLeavesTheOtherAlone() throws {
    github.serve(Sample.otherMarketplace.apiPath, Sample.file([Sample.entry(try Sample.pin(Sample.bytes()))]))

    let listings = marketplaces([Sample.marketplace, Sample.otherMarketplace]).listings(olderThan: nil)

    #expect(listings.map(\.marketplace) == [Sample.marketplace, Sample.otherMarketplace])
    #expect(listings.first?.error != nil)
    #expect(listings.first?.entries.isEmpty == true)
    #expect(listings.last?.error == nil)
    #expect(listings.last?.entries.map(\.id) == [Sample.id])
  }

  // MARK: Failures

  /// The error names the file, because a private repository and a wrong path give the same 404.
  @Test func aMissingFileNamesItsPathAndRepository() throws {
    let error = try #require(marketplaces().listings(olderThan: nil).first?.error)

    #expect(error.contains(Sample.marketplace.path) && error.contains(Sample.marketplace.repo), "\(error)")
    #expect(error.contains("it isn't there, or your gh login can't see it"), "\(error)")
  }

  @Test func ghWithoutALoginSaysHowToSignIn() throws {
    github.answer(Sample.marketplace.apiPath, Self.signedOut)

    let error = try #require(marketplaces().listings(olderThan: nil).first?.error)

    #expect(error.contains("gh auth login"), "\(error)")
  }

  @Test(arguments: [
    (CommandResult(status: 1, stdout: "", stderr: "gh: API rate limit exceeded (HTTP 403)\n"), "rate limit exceeded"),
    (CommandResult(status: 2, stdout: "", stderr: ""), "gh exited with status 2"),
  ])
  func anyOtherFailureOfGhKeepsItsReason(_ result: CommandResult, _ reason: String) throws {
    github.answer(Sample.marketplace.apiPath, result)

    let error = try #require(marketplaces().listings(olderThan: nil).first?.error)

    #expect(error.contains(reason), "\(error)")
  }

  /// gh can print its whole answer and exit 0 after sbd's time limit. The output can also be cut, so sbd uses none.
  @Test func aTimeoutIsAnErrorEvenWithAWholeAnswer() throws {
    let data = Sample.bytes()
    let pin = try Sample.pin(data)
    var listing = FakeContents.file(Sample.file([Sample.entry(pin)]))
    listing.timedOut = true
    github.answer(Sample.marketplace.apiPath, listing)
    var manifest = FakeContents.file(data)
    manifest.timedOut = true
    github.answer(pin.apiPath, manifest)
    let marketplaces = marketplaces()

    let read = try #require(marketplaces.listings(olderThan: nil).first)

    #expect(read.error != nil)
    #expect(read.entries.isEmpty)
    #expect(throws: (any Error).self) { try marketplaces.manifest(at: pin) }
  }

  @Test func aLaterSchemaNeedsANewerSwitchboard() throws {
    github.serve(Sample.marketplace.apiPath, Data(#"{"schema": 2, "name": 7}"#.utf8))

    let error = try #require(marketplaces().listings(olderThan: nil).first?.error)

    #expect(error.contains("needs a newer Switchboard"), "\(error)")
  }

  @Test func aMarketplaceThatIsNotUTF8IsAnError() throws {
    var data = Sample.file([], name: "Example")
    data.replaceSubrange(try #require(data.range(of: Data("Example".utf8))), with: [0x45, 0xFF])
    _ = try #require(try? MarketplaceFile(text: String(decoding: data, as: UTF8.self)))
    github.serve(Sample.marketplace.apiPath, data)

    let listing = try #require(marketplaces().listings(olderThan: nil).first)

    #expect(listing.error != nil)
  }

  // MARK: The age of a listing

  @Test func aNewListingIsNotReadAgain() throws {
    github.serve(Sample.marketplace.apiPath, Sample.file([], name: "First"))
    let marketplaces = marketplaces()
    _ = marketplaces.listings(olderThan: nil)
    github.serve(Sample.marketplace.apiPath, Sample.file([], name: "Second"))

    let listings = marketplaces.listings(olderThan: 600_000)

    #expect(listings.map(\.name) == ["First"])
    #expect(github.calls.count == 1)
  }

  @Test(arguments: [nil, 0, 1] as [Int64?]) func anOlderListingIsReadAgain(_ age: Int64?) throws {
    github.serve(Sample.marketplace.apiPath, Sample.file([], name: "First"))
    let marketplaces = marketplaces()
    _ = marketplaces.listings(olderThan: nil)
    github.serve(Sample.marketplace.apiPath, Sample.file([], name: "Second"))
    usleep(20_000)

    let listings = marketplaces.listings(olderThan: age)

    #expect(listings.map(\.name) == ["Second"])
    #expect(github.calls.count == 2)
  }

  @Test func theFirstListingIsReadWhateverItsAge() throws {
    github.serve(Sample.marketplace.apiPath, Sample.file([]))

    let listings = marketplaces().listings(olderThan: 600_000)

    #expect(listings.first?.error == nil)
    #expect(github.calls == [Sample.marketplace.apiPath])
  }

  /// A user who signs in to gh and looks again sees the entries.
  @Test func aFailedListingIsReadAgainWhateverItsAge() throws {
    github.answer(Sample.marketplace.apiPath, Self.signedOut)
    github.serve(Sample.otherMarketplace.apiPath, Sample.file([]))
    let marketplaces = marketplaces([Sample.marketplace, Sample.otherMarketplace])
    try #require(marketplaces.listings(olderThan: nil).first?.error != nil)
    let calls = github.calls.count
    github.serve(Sample.marketplace.apiPath, Sample.file([], name: "First"))

    let listings = marketplaces.listings(olderThan: 600_000)

    #expect(listings.map(\.error) == [nil, nil])
    #expect(listings.first?.name == "First")
    #expect(github.calls.dropFirst(calls) == [Sample.marketplace.apiPath], "the good listing is still new")
  }

  /// Two reads at once: the one that began first ends last, and its older answer doesn't stay.
  @Test func aSlowReadDoesNotReplaceALaterOne() throws {
    github.serve(Sample.marketplace.apiPath, Sample.file([], name: "New"))
    let old = FakeContents.file(Sample.file([], name: "Old"))
    let github = github
    let isFirst = OSAllocatedUnfairLock(initialState: true)
    let later = OSAllocatedUnfairLock<(() -> Void)?>(uncheckedState: nil)
    let marketplaces = Marketplaces([Sample.marketplace]) { path in
      let first = isFirst.withLock { first in
        defer { first = false }
        return first
      }
      guard first else { return try github.run(path) }
      usleep(20_000)
      later.withLockUnchecked { $0 }?()
      return old
    }
    later.withLockUnchecked { $0 = { _ = marketplaces.listings(olderThan: nil) } }

    _ = marketplaces.listings(olderThan: nil)

    #expect(marketplaces.listings(olderThan: 600_000).map(\.name) == ["New"])
  }

  // MARK: A pinned manifest

  @Test func aManifestComesAsItsExactBytesFromItsCommit() throws {
    let data = Sample.bytes()
    let pin = try Sample.pin(data)
    github.serve(pin, data)

    let read = try marketplaces().manifest(at: pin)

    #expect(read == data)
    #expect(
      github.calls == [
        "repos/\(Sample.repo)/contents/\(Sample.path)?ref=\(Sample.commit)",
        "repos/\(Sample.repo)/compare/HEAD...\(Sample.commit)?per_page=1&page=2",
      ])
  }

  @Test func theNewestCommitOfTheDefaultBranchIsAccepted() throws {
    let data = Sample.bytes()
    let pin = try Sample.pin(data)
    github.serve(pin, data, status: "identical")

    #expect(try marketplaces().manifest(at: pin) == data)
  }

  /// GitHub serves a fork's commit under the parent's name, so the file and its hash are right here.
  @Test(arguments: ["diverged", "ahead", ""]) func aCommitOutsideTheDefaultBranchIsRefused(_ status: String) throws {
    let data = Sample.bytes()
    let pin = try Sample.pin(data)
    github.serve(pin, data, status: status)

    let error = message { _ = try marketplaces().manifest(at: pin) }

    #expect(error?.contains("isn't on the default branch of \(pin.repo)") == true, "\(error ?? "no error")")
  }

  static let failedCompares = [
    Named("no such commit", FakeContents.notFound),
    Named("no JSON", CommandResult(status: 0, stdout: "behind", stderr: "")),
    Named("no status", CommandResult(status: 0, stdout: "{}", stderr: "")),
  ]

  @Test(arguments: failedCompares) func aCommitThatGitHubDoesNotCompareIsRefused(_ answer: Named<CommandResult>) throws
  {
    let data = Sample.bytes()
    let pin = try Sample.pin(data)
    github.serve(pin, data)
    github.answer(pin.comparePath, answer.value)

    #expect(message { _ = try marketplaces().manifest(at: pin) }?.contains(pin.commit) == true)
  }

  /// Each file is still a manifest that asks for the same permissions, so only the hash refuses it.
  static let changedBytes: [Named<Data>] = {
    let data = SampleExtension.bytes()
    var letter = data
    letter[letter.range(of: Data("Open tickets.".utf8))!.lowerBound] = UInt8(ascii: "o")
    return [
      Named("one changed byte", letter),
      Named("no last line break", data.dropLast()),
      Named("one more line break", data + Data("\n".utf8)),
    ]
  }()

  @Test(arguments: changedBytes) func aManifestWithOtherBytesIsRefused(_ changed: Named<Data>) throws {
    let pinned = try ExtensionManifest(text: String(decoding: Sample.bytes(), as: UTF8.self), allowLoopback: false)
    let served = try ExtensionManifest(text: String(decoding: changed.value, as: UTF8.self), allowLoopback: false)
    try #require(served.permissions.hash == pinned.permissions.hash)
    let pin = try Sample.pin(Sample.bytes())
    github.serve(pin, changed.value)

    let error = message { _ = try marketplaces().manifest(at: pin) }

    #expect(error?.contains("SHA-256") == true, "\(error ?? "no error")")
  }

  /// The hash is right, and the text with a replacement character is a good manifest. So only a check of the bytes
  /// refuses a text that isn't the one that sbd hashed.
  @Test func aManifestThatIsNotUTF8IsRefusedAlsoWithTheRightHash() throws {
    let data = Sample.notUTF8()
    _ = try #require(try? ExtensionManifest(text: String(decoding: data, as: UTF8.self), allowLoopback: false))
    let pin = try Sample.pin(data)
    github.serve(pin, data)

    let error = message { _ = try marketplaces().manifest(at: pin) }

    #expect(error?.contains("UTF-8") == true, "\(error ?? "no error")")
  }

  @Test func aManifestOverTheLimitIsRefused() throws {
    let data = Sample.bytes()
    let limit = ExtensionManifest.maxBytes
    let full = data + Data(repeating: 0x20, count: limit - data.count)
    let over = full + Data([0x20])
    let (fullPin, overPin) = (try Sample.pin(full), try Sample.pin(over, path: "tickets/over.json"))
    github.serve(fullPin, full)
    github.serve(overPin, over)
    let marketplaces = marketplaces()

    #expect(try marketplaces.manifest(at: fullPin) == full)
    #expect(throws: (any Error).self) { try marketplaces.manifest(at: overPin) }
  }

  @Test func aMissingManifestNamesItsPathAndRepository() throws {
    let pin = try Sample.pin(Sample.bytes())

    let error = try #require(message { _ = try marketplaces().manifest(at: pin) })

    #expect(error.contains(pin.path) && error.contains(pin.repo), "\(error)")
    #expect(error.contains("it isn't there, or your gh login can't see it"), "\(error)")
  }

  @Test func aManifestWithoutALoginSaysHowToSignIn() throws {
    let pin = try Sample.pin(Sample.bytes())
    github.answer(pin.apiPath, Self.signedOut)

    let error = message { _ = try marketplaces().manifest(at: pin) }

    #expect(error?.contains("gh auth login") == true, "\(error ?? "no error")")
  }

  // MARK: gh as sbd runs it

  /// sbd's own closure, with a script in place of gh.
  @Test func sbdRunsGhApiWithThePath() throws {
    let folder = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    try FakeContents.file(Sample.file([])).stdout
      .write(toFile: "\(folder)/answer.json", atomically: true, encoding: .utf8)
    try writeStub("\(folder)/gh", "printf '%s\\n' \"$*\" >> '\(folder)/calls'\ncat '\(folder)/answer.json'")

    try withService(config: ["github": ["gh": .string("\(folder)/gh"), "pollSeconds": 0]]) { service, _ in
      let answer = service.handleOnLargeStack(Request(op: "extension-browse"))

      let listings = try JSONCoding.convert(try #require(answer.result), to: [MarketplaceListing].self)
      #expect(listings.map(\.marketplace) == [.builtIn])
      #expect(listings.first?.error == nil)
    }

    let calls = try String(contentsOfFile: "\(folder)/calls", encoding: .utf8)
    #expect(calls == "api \(MarketplaceRef.builtIn.apiPath)\n")
  }

  @Test func aMissingGhIsTheListingsError() throws {
    try withService(config: ["github": ["gh": "/nonexistent/sbtest-gh", "pollSeconds": 0]]) { service, _ in
      let answer = service.handleOnLargeStack(Request(op: "extension-browse"))

      let listings = try JSONCoding.convert(try #require(answer.result), to: [MarketplaceListing].self)
      let error = try #require(listings.first?.error)
      #expect(error.contains("gh auth login"), "\(error)")
    }
  }
}
