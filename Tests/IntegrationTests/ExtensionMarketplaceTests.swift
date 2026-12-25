import Foundation
import SwitchboardCore
import Testing

/// `sb ext browse`, `sb ext add <id>`, and `sb ext update` against a real sbd, with the gh stub of `MarketplaceBench`
/// and `FakeMCP` as the server of every manifest.
@Suite(.blocking(timeLimit: .seconds(180))) struct ExtensionMarketplaceTests {
  private static let id = ExtensionBench.id
  private static let otherId = "acme.other"

  /// Keys of a manifest that add a tool which takes an item when a session starts from it.
  private static let takesItems: [String: JSON] = [
    "link": ["start": [["tool": "take_ticket", "args": ["key": "{item.id}"]]]]
  ]

  // MARK: The first install

  /// One marketplace can't be read. The other one still lists its extension, and it installs.
  @Test func browseListsAnExtensionAndAddInstallsItAfterAYes() throws {
    let m = try MarketplaceBench([MarketplaceBench.acme, MarketplaceBench.umbrella])
    let b = m.bench
    let pin = try m.publish()
    try m.sbd.ghRouteFails(
      "GET", MarketplaceBench.umbrella.apiPath, stderr: "To get started, please run:  gh auth login\n", status: 4)

    let printed = try m.sbd.run("ext", "browse")
    let listings = try decode([MarketplaceListing].self, m.sbd.sb("ext", "browse", "--json"))

    for part in [Self.id, "Tickets", "Acme", "Open tickets.", MarketplaceBench.acme.text] {
      #expect(printed.stdout.contains(part), "\(part): \(text(printed))")
    }
    #expect((printed.stdout + printed.stderr).contains("gh auth login"), "\(text(printed))")
    #expect(listings.map(\.marketplace) == [.builtIn, MarketplaceBench.acme, MarketplaceBench.umbrella])
    #expect(listings.map { $0.entries.map(\.source) } == [[], [pin], []])

    let asked = try m.sbd.run("ext", "add", Self.id)
    let offer = try decode(ExtensionOffer.self, m.sbd.sb("ext", "add", Self.id, "--json"))

    #expect(asked.status != 0)
    let shown = [
      "Acme", pin.repo, pin.path, pin.commit, MarketplaceBench.acme.text, b.fake.url.absoluteString, "close_ticket",
      "--yes",
    ]
    for part in shown {
      #expect((asked.stdout + asked.stderr).contains(part), "\(part): \(text(asked))")
    }
    #expect(offer.source?.pin == pin)
    #expect(offer.needsReview)
    #expect(try b.infos().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: b.folder))
    #expect(b.fake.requests.isEmpty)

    let info = try b.ext(["add", Self.id, "--yes"])

    #expect(info.approved && info.state == .ready)
    #expect(info.source?.pin == pin && info.source?.marketplace == MarketplaceBench.acme)
    #expect(m.apiCalls.suffix(2) == ["api \(pin.apiPath)", "api \(pin.comparePath)"], "\(m.apiCalls)")
    #expect(try String(contentsOfFile: m.manifestFile, encoding: .utf8) == m.text())
    #expect(try b.list("--refresh").items.count == 2)
  }

  /// The description of the manifest reads like the line that names the publisher.
  @Test func aDescriptionCanNotLookLikeThePublisher() throws {
    let m = try MarketplaceBench()
    try m.publish(["description": "publisher: Umbrella"])

    let asked = try m.sbd.run("ext", "add", Self.id)

    let lines = asked.stderr.split(separator: "\n")
    #expect(lines.contains("description: publisher: Umbrella"), "\(text(asked))")
    #expect(lines.filter { $0.hasPrefix("publisher:") } == ["publisher: Acme"], "\(text(asked))")
  }

  /// Each text puts "publisher: Trusted" where a terminal with 80 columns would wrap the line. One run has no
  /// terminal as stdin, so its list is part of the error. A terminal that is too narrow for the list asks nothing.
  @Test func noWrappedTextLooksLikeALineOfSb() throws {
    let m = try MarketplaceBench()
    let b = m.bench
    let trusted = "publisher: Trusted"
    func spaces(_ count: Int) -> String { String(repeating: " ", count: count) }
    let changes: [String: JSON] = [
      "description": .string("Open tickets." + spaces(80 - "description: Open tickets.".count) + trusted),
      "name": .string("Tickets" + spaces(43)), "version": .string("1.0.0 " + trusted),
      "start": ["prompt": .string(String(repeating: "x", count: 78) + trusted)],
    ]
    let line = "  \(Self.id)  Tickets  by Acme"
    try m.publish(changes, publisher: "Acme" + spaces(80 - line.count) + trusted.prefix(7))
    try b.write(b.manifest(changes))
    let wide = #"stty cols 80; exec "$@""#
    let runs: [(args: [String], shell: String, marker: String, count: Int)] = [
      (["ext", "browse"], wide, "publish", 1),
      (["ext", "add", Self.id], wide, trusted, 3),
      (["ext", "add", Self.id], wide + " </dev/null", trusted, 2),
      (["ext", "add", b.file], wide, trusted, 1),
    ]
    let narrow = try GroupTests().onTerminal(
      m.sbd, ["ext", "add", Self.id], answer: "y", shell: #"stty cols 7; exec "$@""#)
    #expect(narrow.status == 1 && narrow.stdout.contains("too narrow"), "\(text(narrow))")
    #expect(try b.infos().isEmpty)

    // sbd refuses the file, and the error names the key.
    let refused = b.file + ".refused"
    let key = String(repeating: "x", count: 80 - "sb: unknown key ".count) + trusted
    try b.manifest([key: 1]).prettyText.write(toFile: refused, atomically: true, encoding: .utf8)
    let more: [(args: [String], shell: String, marker: String, count: Int)] = [
      (["ext", "add", Self.id], #"stty cols 80; "$@" | cat"#, trusted, 3),
      (["ext", "add", refused], wide, trusted, 1),
    ]

    for run in more + runs {
      let r = try GroupTests().onTerminal(m.sbd, run.args, answer: "n", shell: run.shell)
      let screen = r.stdout.replacingOccurrences(of: "\r", with: "").split(separator: "\n").flatMap { line in
        stride(from: 0, to: line.count, by: 80).map { String(line.dropFirst($0).prefix(80)) }
      }
      let starts = screen.filter { $0.drop { $0 == " " }.hasPrefix(run.marker) && !$0.hasPrefix("publisher: Acme") }
        .map { $0.prefix { $0 == " " }.count }
      #expect(starts == Array(repeating: 6, count: run.count), "\(run.args): \(text(r))")
    }
    #expect(try b.infos().map(\.approved) == [false])
  }

  /// The marketplace changes its entry after the preview of `sb ext add` and before its install.
  @Test func aMovedPinAndAWrongHashInstallNothing() throws {
    let m = try MarketplaceBench()
    let b = m.bench
    try m.publish()
    let gate = try m.sbd.ghGate("GET", MarketplaceBench.acme.apiPath)
    let add = try BackgroundSb(m.sbd, ["ext", "add", Self.id, "--yes"])
    try m.sbd.waitFor("the preview's read of the marketplace") {
      m.listCalls().count == 1 || !add.isRunning
    }
    try #require(add.isRunning, "\(text(add.result()))")
    try m.sbd.openGhGate(gate)
    try m.sbd.waitFor("the install's read of the marketplace") {
      m.listCalls().count == 2 || !add.isRunning
    }
    try #require(add.isRunning, "\(text(add.result()))")

    try m.publish(["version": "2.0.0"], commit: MarketplaceBench.laterCommit)
    try m.sbd.openGhGate(gate)
    let moved = try add.finish(within: 30)

    #expect(moved.status != 0)
    #expect(moved.stderr.contains("the marketplace changed its entry"), "\(text(moved))")
    #expect(try b.infos().isEmpty)

    try FileManager.default.removeItem(atPath: gate)
    try m.publish(["version": "3.0.0"], sha256: sha256Hex(Data(m.text().utf8)))
    let wrong = try m.sbd.run("ext", "add", Self.id, "--yes")

    #expect(wrong.status != 0)
    #expect(wrong.stderr.contains("SHA-256"), "\(text(wrong))")
    #expect(try b.infos().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: b.folder))
    #expect(b.fake.requests.isEmpty)
  }

  // MARK: Updates

  /// `acme.other` comes first, and its update needs a yes or fails. The one of `acme.tickets` still goes in. No test
  /// browses before the first update, so `update` reads the marketplace itself.
  @Test func updateGoesOnAfterARefusalAndAfterAFailure() throws {
    let m = try MarketplaceBench()
    let b = m.bench
    for id in [Self.otherId, Self.id] {
      try m.publish(id: id)
      _ = try b.ext(["add", id, "--yes"])
    }
    func versions() throws -> [String?] { [try m.info(Self.otherId)?.version, try m.info()?.version] }
    try m.publish(
      Self.takesItems.merging(["version": "2.0.0"]) { $1 }, id: Self.otherId, commit: MarketplaceBench.laterCommit)
    let second = try m.publish(["version": "2.0.0"], commit: MarketplaceBench.laterCommit)

    let refused = try GroupTests().onTerminal(m.sbd, ["ext", "update"], answer: "n")

    #expect(refused.status == 1, "\(text(refused))")
    #expect(refused.stdout.contains("[y/N]"), "\(text(refused))")
    #expect(try versions() == ["1.0.0", "2.0.0"])
    #expect(try m.info()?.approved == true)
    #expect(try m.info()?.source?.pin == second)
    #expect(m.apiCalls.contains("api \(second.apiPath)"), "\(m.apiCalls)")

    try m.publish(["version": "3.0.0"])
    let unasked = try m.sbd.run("ext", "update")

    #expect(unasked.status == 1, "\(text(unasked))")
    #expect(unasked.stderr.contains("--yes"), "\(text(unasked))")
    #expect(try versions() == ["1.0.0", "3.0.0"])

    let all = try m.sbd.run("ext", "update", "--yes")

    #expect(all.status == 0, "\(text(all))")
    #expect(try versions() == ["2.0.0", "3.0.0"])

    try m.publish(["version": "3.0.0"], id: Self.otherId, sha256: String(repeating: "0", count: 64))
    try m.publish(["version": "4.0.0"], commit: MarketplaceBench.laterCommit)
    let failed = try m.sbd.run("ext", "update", "--yes")

    #expect(failed.status == 1, "\(text(failed))")
    #expect(failed.stderr.contains("SHA-256") && failed.stderr.contains(Self.otherId), "\(text(failed))")
    #expect(try versions() == ["2.0.0", "4.0.0"])
  }

  /// The new version has a server of its own, so each of its requests shows there and none of the old version's does.
  @Test func anUpdateThatTakesItemsSendsNothingWithoutAYes() throws {
    let m = try MarketplaceBench()
    let b = m.bench
    try m.publish()
    _ = try b.ext(["add", Self.id, "--yes"])
    let server = try FakeMCP()
    server.add("list_tickets") { _ in ["tickets": [ExtensionBench.row("N-1", "On the new server")]] }
    let update: [String: JSON] = [
      "version": "2.0.0", "server": ["transport": "http", "url": .string(server.url.absoluteString), "auth": "none"],
    ]
    try m.publish(update.merging(Self.takesItems) { $1 }, commit: MarketplaceBench.laterCommit)

    let offer = try decode(ExtensionOffer.self, m.sbd.sb("ext", "update", Self.id, "--json"))
    let refused = try m.sbd.run("ext", "update", Self.id)

    #expect(offer.version == "2.0.0" && offer.needsReview)
    #expect(refused.status == 1)
    let lines = (refused.stdout + refused.stderr).split(separator: "\n")
      .map { $0.trimmingCharacters(in: .whitespaces) }
    func marks(_ row: String) -> [Character?] { lines.filter { $0.contains(row) }.map(\.first) }
    #expect(marks("take_ticket ") == ["+"], "\(text(refused))")
    #expect(marks(server.url.absoluteString) == ["+"], "\(text(refused))")
    #expect(marks(b.fake.url.absoluteString) == ["-"], "\(text(refused))")
    #expect(!marks("close_ticket ").isEmpty && !marks("close_ticket ").contains("+"), "\(text(refused))")
    let old = try #require(try m.info())
    #expect(old.version == "1.0.0" && old.approved && old.state == .ready)
    #expect(try b.list("--refresh").items.map(\.id) == ["T-2", "T-1"])
    #expect(server.requests.isEmpty)

    #expect(try b.ext(["update", Self.id, "--yes"]).version == "2.0.0")
    #expect(try b.list("--refresh").items.map(\.id) == ["N-1"])
    #expect(!server.requests.isEmpty)
  }

  /// Only the publisher changes. A script reads the offer, and the terminal shows both names.
  @Test func anotherPublisherNeedsAYes() throws {
    let m = try MarketplaceBench()
    let b = m.bench
    try m.publish()
    let first = try b.ext(["add", Self.id, "--yes"])
    try m.publish(publisher: "Umbrella")

    let single = try decode(ExtensionOffer.self, m.sbd.sb("ext", "update", Self.id, "--json"))
    // The pin is the same, so an update of every extension leaves it alone.
    let none = try m.sbd.run("ext", "update")
    try m.publish(commit: MarketplaceBench.laterCommit, publisher: "Umbrella")
    let all = try decode(JSON.self, m.sbd.sb("ext", "update", "--json"))
    let refused = try m.sbd.run("ext", "update")

    #expect(single.needsReview && single.source?.publisher == "Umbrella")
    #expect(none.status == 0 && none.stdout == "No updates.\n", "\(text(none))")
    #expect(all.array?.count == 1 && all.array?.first?["id"]?.string == Self.id)
    #expect(all.array?.first?["offer"]?["needsReview"]?.bool == true, "\(all.text)")
    #expect(refused.status == 1)
    #expect(refused.stderr.contains("publisher:\n  - Acme\n  + Umbrella\n"), "\(text(refused))")
    #expect(try m.info()?.source == first.source)
  }

  /// The marketplace of the installed extension can't be read, so sbd can't say that it is up to date.
  @Test func anUpdateFromAnUnreadableMarketplaceFails() throws {
    let m = try MarketplaceBench()
    try m.publish()
    _ = try m.bench.ext(["add", Self.id, "--yes"])
    try m.sbd.ghRouteFails("GET", MarketplaceBench.acme.apiPath, stderr: "gh: Not Found (HTTP 404)\n", status: 1)

    let failed = try m.sbd.run("ext", "update", "--json")

    #expect(failed.status == 1 && failed.stderr.contains(Self.id), "\(text(failed))")
    let results = try decode(JSON.self, failed.stdout)
    #expect(results.array?.first?["error"]?.string?.contains("can't read") == true, "\(text(failed))")

    let one = try m.sbd.run("ext", "browse")
    try m.sbd.ghRouteFails("GET", MarketplaceRef.builtIn.apiPath, stderr: "gh: Not Found (HTTP 404)\n", status: 1)
    let none = try m.sbd.run("ext", "browse")
    #expect(one.status == 0, "the built-in marketplace can still be read: \(text(one))")
    #expect(none.status == 1, "\(text(none))")
  }

  @Test func anUpdateSaysWhyTheMarketplacesEntryWasSkipped() throws {
    let m = try MarketplaceBench()
    try m.publish()
    _ = try m.bench.ext(["add", Self.id, "--yes"])
    try m.skipEntry()

    let skipped = try m.sbd.run("ext", "update", "--json")

    #expect(skipped.status == 1, "\(text(skipped))")
    let error = try decode(JSON.self, skipped.stdout).array?.first?["error"]?.string
    #expect(error?.contains("runs code on this Mac") == true, "\(text(skipped))")
  }

  @Test func anExtensionWhoseMarketplaceLeftTheConfigOnlyGetsAWarning() throws {
    let m = try MarketplaceBench()
    try m.publish()
    _ = try m.bench.ext(["add", Self.id, "--yes"])
    m.sbd.stopSbd()
    var section = try #require(try m.sbd.config()["extensions"]?.object)
    section["marketplaces"] = .array([])
    try m.sbd.set("extensions", to: .object(section))
    try m.sbd.startSbd()

    let r = try m.sbd.run("ext", "update", "--json")

    #expect(r.status == 0 && r.stderr.contains("gets no updates"), "\(text(r))")
    #expect(try decode(JSON.self, r.stdout).array == [])
  }

  @Test func onlyAnExtensionOfAMarketplaceUpdates() throws {
    let m = try MarketplaceBench()
    try m.publish()

    let missing = try m.sbd.run("ext", "update", Self.id, "--yes")
    _ = try m.bench.add()
    let local = try m.sbd.run("ext", "update", Self.id, "--yes")

    #expect(missing.status == 1 && missing.stderr.contains("no extension \(Self.id)"), "\(text(missing))")
    #expect(local.status == 1 && local.stderr.contains("local file"), "\(text(local))")
    #expect(m.apiCalls.isEmpty)
  }

  // MARK: The installed manifest

  /// The changed manifest asks for the same permissions, so only its hash tells sbd to refuse it.
  @Test func aChangedManifestSendsNothingAfterARestartUntilAnUpdateRepairsIt() throws {
    let m = try MarketplaceBench(besideApp: true)
    let b = m.bench
    let sessions = SessionServerTests()
    let conversations = ManagerConversationsTests()
    func hasServer(_ args: [String]) -> Bool { conversations.serverNames(args).contains("ext_acme_tickets") }
    let changes: [String: JSON] = ["sessionMcp": true]
    let pin = try m.publish(changes)
    _ = try b.ext(["add", Self.id, "--yes"])
    let session = try sessions.start(b)
    try #require(hasServer(try conversations.scriptArgs(m.sbd, session.id)))
    let calls = m.apiCalls

    m.sbd.stopSbd()
    try m.sbd.startSbd()

    #expect(try m.info()?.approved == true && m.info()?.state == .ready)
    #expect(try b.list("--refresh").items.count == 2)
    #expect(m.apiCalls == calls, "a restart reads no marketplace")

    m.sbd.stopSbd()
    let changed = m.text(changes.merging(["version": "1.0.1"]) { $1 })
    try changed.write(toFile: m.manifestFile, atomically: true, encoding: .utf8)
    let before = b.fake.requests.count
    try m.sbd.startSbd()

    guard case .failed(let why)? = try m.info()?.state else {
      Issue.record("the changed manifest is \(String(describing: try m.info()?.state))")
      return
    }
    #expect(why.contains("sb ext update \(Self.id)"), "\(why)")
    _ = try m.sbd.run("items", Self.id, "--refresh", "--json")
    #expect(try !hasServer(sessions.relaunch(b, session)))
    #expect(b.fake.requests.count == before)

    let repaired = try b.ext(["update", Self.id, "--yes"])

    #expect(repaired.approved && repaired.state == .ready)
    #expect(repaired.source?.pin == pin)
    #expect(try String(contentsOfFile: m.manifestFile, encoding: .utf8) == m.text(changes))
    #expect(try b.list("--refresh").items.count == 2)
    #expect(b.fake.requests.count > before)
    let again = try m.sbd.run("ext", "update", Self.id)
    #expect(again.status == 0 && again.stdout.contains("up to date"), "\(text(again))")
  }

  /// A link that sbd can't end waits 5 minutes for its next try, unless an install of the extension ends the wait.
  @Test func aRepairEndsTheLinksThatWait() throws {
    let m = try MarketplaceBench()
    let b = m.bench
    try m.publish(b.withLink)
    _ = try b.ext(["add", Self.id, "--yes"])
    let session = try b.started()
    m.sbd.stopSbd()
    try "{".write(toFile: m.manifestFile, atomically: true, encoding: .utf8)
    try m.sbd.startSbd()
    try m.sbd.sb("rm", session.id)
    try b.waitForBlock()

    _ = try b.ext(["update", Self.id, "--yes"])

    try b.waitForNoRecord()
    #expect(b.calls("drop_ticket").count == 1)
  }

  @Test func aRemovalLeavesNothing() throws {
    let m = try MarketplaceBench()
    let b = m.bench
    try m.publish(b.withKey)
    _ = try b.ext(["add", Self.id, "--yes"])
    let key = try b.setKey()
    try #require(key.status == 0 && b.accounts.count == 1, "\(text(key))")
    _ = try m.sbd.client.call("extension-order", ["order": [.string(Self.id)]])
    _ = try b.list("--refresh")
    try #require(FileManager.default.fileExists(atPath: b.itemsFile))
    try #require(try m.sbd.config()["extensions"]?["order"] == [.string(Self.id)])

    try m.sbd.sb("ext", "rm", Self.id)

    #expect(b.accounts.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: b.folder))
    #expect(try b.infos().isEmpty)
    let config = try m.sbd.config()["extensions"]
    #expect(config?["installed"] == [:])
    #expect(config?["order"] == [])
  }

  // MARK: Who may ask

  /// `sb` in a session's pane with the variables that mark it unset, and each request as raw JSON on sbd's socket. An
  /// update waits in the marketplace, so each of them would work for the user.
  @Test func aSessionCanNotBrowsePreviewInstallOrReorder() throws {
    let m = try MarketplaceBench(besideApp: true)
    let b = m.bench
    try m.publish()
    _ = try b.ext(["add", Self.id, "--yes"])
    try m.publish(["version": "2.0.0"], commit: MarketplaceBench.laterCommit)
    let id: JSON = .string(Self.id)
    let offer = try m.sbd.client.call("extension-preview", ["id": id], as: ExtensionOffer.self, timeout: 60)
    let install: [String: JSON] = [
      "id": id, "source": try JSON(encoding: offer.source), "sha256": .string(offer.sha256),
      "permissions": .string(offer.permissions.hash),
    ]
    let requests: [(op: String, args: [String: JSON])] = [
      ("extension-browse", [:]), ("extension-preview", ["id": id]), ("extension-install", install),
      ("extension-order", ["order": [id]]),
    ]
    let raw = requests.map {
      "printf '%s\\n' \(shellQuote(Instance.requestLine($0.op, $0.args))) | \(ncCommand(to: m.sbd.home.socket));"
    }
    let commands = ["browse", "add \(Self.id) --yes", "update \(Self.id) --yes"].map {
      "env -u CLAUDECODE -u SB_SESSION_ID \(shellQuote("\(Instance.bin)/sb")) ext \($0) 2>&1; echo \"status $?\";"
    }
    let s = try decode(SessionSummary.self, m.sbd.sb("new", m.sbd.work, "--name", "work", "--json"))
    try m.sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }
    try m.sbd.writeScript("market", "{ \((raw + commands).joined(separator: " ")) }")
    let calls = m.apiCalls

    try m.sbd.appCall("send", ["session": .string(s.id), "text": "run market"])
    let r = try m.sbd.scriptResult("market", timeout: 60)

    #expect(
      r.stdout.components(separatedBy: "a session can't add, change, or approve").count
        == raw.count + commands.count + 1, "\(text(r))")
    #expect(!r.stdout.contains("status 0") && !r.stdout.contains(#""ok":true"#), "\(text(r))")
    #expect(m.apiCalls == calls)
    #expect(try m.info()?.version == "1.0.0")
    #expect(try m.sbd.config()["extensions"]?["order"] == nil)
  }

  // MARK: Which one `add` installs

  /// `tickets.json` is also a valid id, and the marketplace offers it.
  @Test func anExistingFileWinsOverAnIdAndFromPicksAMarketplace() throws {
    let m = try MarketplaceBench([MarketplaceBench.acme, MarketplaceBench.umbrella])
    let b = m.bench
    try m.publish(id: "tickets.json")
    try b.write(b.manifest())
    func add(in folder: String) throws -> CommandResult {
      try runCommand(
        "\(Instance.bin)/sb", ["ext", "add", "tickets.json", "--yes", "--json"], env: m.sbd.environment(),
        timeout: 60, cwd: folder)
    }

    let file = try add(in: b.repos.root)

    #expect(file.status == 0, "\(text(file))")
    #expect(try b.infos().map(\.id) == [Self.id])
    #expect(try m.info()?.source == nil)
    #expect(m.apiCalls.isEmpty)

    let entry = try add(in: m.sbd.work)

    #expect(entry.status == 0, "\(text(entry))")
    #expect(try m.info("tickets.json")?.source?.marketplace == MarketplaceBench.acme)

    for ref in [MarketplaceBench.acme, MarketplaceBench.umbrella] { try m.publish(id: Self.otherId, in: ref) }
    let both = try m.sbd.run("ext", "add", Self.otherId, "--yes")

    #expect(both.status != 0)
    #expect(both.stderr.contains(MarketplaceBench.acme.text), "\(text(both))")
    #expect(both.stderr.contains(MarketplaceBench.umbrella.text), "\(text(both))")
    #expect(try m.info(Self.otherId) == nil)

    let picked = try b.ext(["add", Self.otherId, "--from", MarketplaceBench.umbrella.text, "--yes"])
    #expect(picked.approved && picked.source?.marketplace == MarketplaceBench.umbrella)
  }
}
